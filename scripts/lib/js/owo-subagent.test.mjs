import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { after, describe, it } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parseTicketJsonOutput, runTicketCli } from './subagent-tracker.mjs';

const currentDir = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(currentDir, '../../..');
const guardExtPath = path.join(repoRoot, '.pi', 'extensions', 'owo-guard.ts');
const subagentExtPath = path.join(repoRoot, '.pi', 'extensions', 'owo-subagent.ts');
const realTicketShPath = path.join(repoRoot, 'tools', 'ticket', 'ticket.sh');

const scratchRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'owo-subagent-'));
after(() => {
  fs.rmSync(scratchRoot, { recursive: true, force: true });
});

describe('subagent-tracker --json contract & fail-closed parsing (Acceptance Criterion 3)', () => {
  it('parses valid claim/handoff/renew/verify/release JSON and fails closed on prose, mismatched action, null leases, or missing fields', () => {
    const valid = parseTicketJsonOutput(
      'claim',
      JSON.stringify({
        action: 'claim',
        status: 'claimed',
        issue: 195,
        actor: 'ck@host/a1',
        actor_type: 'agent',
        driver: 'ck@host/drv',
        lease_epoch: 1,
        expires_at: '2099-01-01T00:00:00Z',
        branch: 'main',
      }),
    );
    assert.equal(valid.ok, true);
    assert.equal(valid.epoch, 1);
    assert.equal(valid.expiresAt, '2099-01-01T00:00:00Z');

    const humanValid = parseTicketJsonOutput(
      'claim',
      JSON.stringify({
        action: 'claim',
        status: 'claimed',
        issue: 195,
        actor: 'alice@mbp/h1',
        actor_type: 'human',
        driver: null,
        lease_epoch: 1,
        expires_at: null,
        branch: 'main',
      }),
    );
    assert.equal(humanValid.ok, true);
    assert.equal(humanValid.expiresAt, null);

    // Counterexample: non-JSON prose fails closed instead of silently returning epoch: undefined
    const proseFail = parseTicketJsonOutput(
      'claim',
      'claimed #195 actor=ck@host/a1 type=agent epoch=1 expires=2099-01-01T00:00:00Z',
    );
    assert.equal(proseFail.ok, false);
    assert.match(proseFail.error, /invalid JSON/i);

    // Counterexample: omitting lease_epoch fails closed
    const missingEpoch = parseTicketJsonOutput(
      'claim',
      JSON.stringify({ action: 'claim', status: 'claimed', issue: 195, actor: 'ck@host/a1', expires_at: '2099-01-01T00:00:00Z' }),
    );
    assert.equal(missingEpoch.ok, false);
    assert.match(missingEpoch.error, /lease_epoch/);

    // Counterexample: null-lease closed_unclaimed / noop responses must NOT bypass actor/epoch checks
    const closedUnclaimed = parseTicketJsonOutput(
      'verify',
      JSON.stringify({ action: 'verify', status: 'closed_unclaimed', issue: 195, actor: null, lease_epoch: null, expires_at: null }),
    );
    assert.equal(closedUnclaimed.ok, false);
    assert.match(closedUnclaimed.error, /actor/);

    const noopRelease = parseTicketJsonOutput(
      'release',
      JSON.stringify({ action: 'release', status: 'noop', issue: 195, actor: 'ck@host/a1', lease_epoch: null, expires_at: null }),
    );
    assert.equal(noopRelease.ok, false);
    assert.match(noopRelease.error, /lease_epoch/);

    // Counterexample: mismatched action, missing status, or handoff missing from_actor/to_actor fail closed
    assert.equal(
      parseTicketJsonOutput('verify', JSON.stringify({ action: 'claim', status: 'ok', issue: 195, actor: 'ck@host/a1', lease_epoch: 1, expires_at: '2099-01-01T00:00:00Z' })).ok,
      false,
    );
    assert.equal(
      parseTicketJsonOutput('verify', JSON.stringify({ action: 'verify', issue: 195, actor: 'ck@host/a1', lease_epoch: 1, expires_at: '2099-01-01T00:00:00Z' })).ok,
      false,
    );
    assert.equal(
      parseTicketJsonOutput('handoff', JSON.stringify({ action: 'handoff', status: 'handed_off', issue: 195, actor: 'drv@host/1', lease_epoch: 2, expires_at: '2099-01-01T00:00:00Z' })).ok,
      false,
    );
    assert.equal(
      parseTicketJsonOutput('verify', JSON.stringify({ action: 'verify', status: 'ok', issue: 195, lease_epoch: 1, expires_at: '2099-01-01T00:00:00Z' })).ok,
      false,
    );
  });

  it('integrates directly with real tools/ticket/ticket.sh --json against a bare git remote (including --reason=--json)', async () => {
    const mod = await import(pathToFileURL(subagentExtPath).href);
    const { createSubagentRuntime } = mod;

    const realRoot = path.join(scratchRoot, 'real-ticket-json');
    const bareOrigin = path.join(realRoot, 'origin.git');
    const workDir = path.join(realRoot, 'work');
    const binDir = path.join(realRoot, 'bin');
    fs.mkdirSync(bareOrigin, { recursive: true });
    fs.mkdirSync(workDir, { recursive: true });
    fs.mkdirSync(binDir, { recursive: true });

    execFileSync('git', ['init', '--bare', '-q', bareOrigin]);
    execFileSync('git', ['-C', workDir, 'init', '-q', '-b', 'main']);
    execFileSync('git', ['-C', workDir, 'config', 'user.email', 'test@example.com']);
    execFileSync('git', ['-C', workDir, 'config', 'user.name', 'Test']);
    execFileSync('git', ['-C', workDir, 'remote', 'add', 'origin', bareOrigin]);
    fs.writeFileSync(path.join(workDir, 'README.md'), 'init\n');
    execFileSync('git', ['-C', workDir, 'add', 'README.md']);
    execFileSync('git', ['-C', workDir, 'commit', '-q', '-m', 'init']);
    execFileSync('git', ['-C', workDir, 'push', '-q', '-u', 'origin', 'main']);

    fs.writeFileSync(
      path.join(binDir, 'gh'),
      `#!/usr/bin/env bash
case "$*" in
  "api user") printf '{"login":"me"}\\n'; exit 0 ;;
  *"pulls?state=open"*) printf '[[]]\\n'; exit 0 ;;
  *"pulls?state=closed"*) printf '[[]]\\n'; exit 0 ;;
  *"issue edit"*) exit 0 ;;
  "api repos/"*"/issues/"*)
    printf '{"number":195,"state":"open","title":"T","html_url":"https://github.com/o/r/issues/195","user":{"login":"me"},"assignees":[{"login":"me"}],"labels":[{"name":"runbook:01-plan"}]}\\n'
    exit 0 ;;
esac
exit 1
`,
      { mode: 0o755 },
    );

    const rt = createSubagentRuntime({
      ticketScriptPath: realTicketShPath,
      guardExtensionPath: guardExtPath,
      subagentExtensionPath: subagentExtPath,
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH || ''}`,
        OWO_CLAIM_REMOTE: bareOrigin,
      },
    });

    const claimed = await runTicketCli(
      rt,
      ['claim', '195', '--actor', 'wrk@host/0001', '--driver', 'drv@host/0001', '--repo', 'o/r'],
      workDir,
    );
    assert.equal(claimed.ok, true, claimed.stderr);
    assert.equal(claimed.epoch, 1);
    assert.ok(typeof claimed.expiresAt === 'string' && claimed.expiresAt.endsWith('Z'));

    const verified = await runTicketCli(
      rt,
      ['verify', '195', '--actor', 'wrk@host/0001', '--repo', 'o/r'],
      workDir,
    );
    assert.equal(verified.ok, true, verified.stderr);
    assert.equal(verified.epoch, 1);

    // Passing literal '--json' as a --reason value must still append the real --json flag.
    const handed = await runTicketCli(
      rt,
      ['handoff', '195', '--driver', 'drv@host/0001', '--to', 'drv@host/0001', '--reason=--json', '--repo', 'o/r'],
      workDir,
    );
    assert.equal(handed.ok, true, handed.stderr);
    assert.equal(handed.epoch, 2);

    const released = await runTicketCli(
      rt,
      ['release', '195', '--actor', 'drv@host/0001', '--repo', 'o/r'],
      workDir,
    );
    assert.equal(released.ok, true, released.stderr);
    assert.equal(released.epoch, 2);
  });
});

describe('Pi extension owo-subagent.ts end-to-end INV-1..INV-7 invariants', () => {
  it('enforces all INV-1..INV-7 invariants, Mode 2 --json handoff, abort/SIGKILL teardown, DAG refill, 4-way review, and depth-gated registration', async () => {
    const mod = await import(pathToFileURL(subagentExtPath).href);
    assert.equal(typeof mod.default, 'function');

    const {
      LfJsonlDecoder,
      mapTierToThinking,
      normalizeOwnedFile,
      hasFileCollision,
      selectDispatchableTickets,
      parseOwnedFilesFromIssueBody,
      runPiRpcSession,
      dispatchTicket,
      runReviewFanout,
      runDriveLoop,
      surveyGitHubTickets,
      createSubagentRuntime,
    } = mod;

    // Verify all public named exports remain re-exported from .pi/extensions/owo-subagent.ts
    assert.equal(typeof LfJsonlDecoder, 'function');
    assert.equal(mapTierToThinking('Small'), 'low');
    assert.equal(normalizeOwnedFile('./a.ts'), 'a.ts');
    assert.deepEqual(hasFileCollision(['a.ts'], ['a.ts']), ['a.ts']);
    assert.equal(selectDispatchableTickets([], [], 1).selected.length, 0);
    assert.deepEqual(parseOwnedFilesFromIssueBody('## Owned Files\n- `a.ts`\n'), ['a.ts']);

    const subRoot = path.join(scratchRoot, 'pi-subagent-test');
    const repoDir = path.join(subRoot, 'repo');
    const worktreesRoot = path.join(subRoot, 'worktrees');
    const scratchpadRoot = path.join(subRoot, 'scratchpad');
    const binDir = path.join(subRoot, 'bin');
    const stateDir = path.join(subRoot, 'state');
    fs.mkdirSync(repoDir, { recursive: true });
    fs.mkdirSync(worktreesRoot, { recursive: true });
    fs.mkdirSync(scratchpadRoot, { recursive: true });
    fs.mkdirSync(binDir, { recursive: true });
    fs.mkdirSync(stateDir, { recursive: true });

    fs.writeFileSync(path.join(repoDir, 'README.md'), '# fixture\n');
    execFileSync('git', ['init', '-q', '-b', 'main', repoDir]);
    execFileSync('git', ['-C', repoDir, 'config', 'user.email', 'test@example.com']);
    execFileSync('git', ['-C', repoDir, 'config', 'user.name', 'Test']);
    execFileSync('git', ['-C', repoDir, 'add', '.']);
    execFileSync('git', ['-C', repoDir, 'commit', '-q', '-m', 'init']);

    // Deterministic fake `pi` executable speaking strict 0x0A LF JSONL RPC
    const fakePiScript = path.join(binDir, 'fake-pi.mjs');
    const fakePiPath = path.join(binDir, 'pi');
    fs.writeFileSync(
      fakePiScript,
      `import fs from 'node:fs';

const args = process.argv.slice(2);
const mode = process.env.FAKE_PI_MODE || 'ok';
const recordFile = process.env.FAKE_PI_RECORD || '';
const pidFile = process.env.FAKE_PI_PID_FILE || '';
const delayMs = Number(process.env.FAKE_PI_DELAY_MS || '0');
const fenceStoreFile = process.env.FAKE_PI_FENCE_STORE || '';
const fenceIssue = process.env.FAKE_PI_FENCE_ISSUE || '';

if (pidFile) fs.writeFileSync(pidFile, String(process.pid));

const send = (obj) => {
  process.stdout.write(Buffer.from(JSON.stringify(obj) + '\\n', 'utf8'));
};

let buf = Buffer.alloc(0);
let abortReceived = false;
let workTimer = null;

if (mode === 'stubborn-timeout') {
  process.on('SIGTERM', () => {
    if (recordFile) {
      fs.appendFileSync(recordFile, JSON.stringify({ event: 'sigterm_ignored', pid: process.pid }) + '\\n');
    }
  });
}

process.stdin.on('data', (chunk) => {
  buf = Buffer.concat([buf, chunk]);
  let idx;
  while ((idx = buf.indexOf(0x0a)) !== -1) {
    const line = buf.subarray(0, idx).toString('utf8').replace(/\\r$/, '');
    buf = buf.subarray(idx + 1);
    if (!line) continue;
    const cmd = JSON.parse(line);
    if (recordFile) {
      fs.appendFileSync(
        recordFile,
        JSON.stringify({
          pid: process.pid,
          cwd: process.cwd(),
          args,
          OWO_PI_SUBAGENT: process.env.OWO_PI_SUBAGENT,
          OWO_PI_SUBAGENT_DEPTH: process.env.OWO_PI_SUBAGENT_DEPTH,
          OWO_ACTOR_TYPE: process.env.OWO_ACTOR_TYPE,
          OWO_SESSION_ID: process.env.OWO_SESSION_ID ?? null,
          ts: Date.now(),
          cmd,
        }) + '\\n',
      );
    }

    if (cmd.type === 'prompt') {
      if (mode === 'prompt-error') {
        send({ id: cmd.id, type: 'response', command: 'prompt', success: false, error: 'bad model rejected' });
        continue;
      }
      if (mode === 'malformed-jsonl') {
        send({ id: cmd.id, type: 'response', command: 'prompt', success: true });
        process.stdout.write(Buffer.from('not-valid-json\\n', 'utf8'));
        send({ type: 'agent_settled' });
        continue;
      }
      if (mode === 'no-trailing-lf') {
        send({ id: cmd.id, type: 'response', command: 'prompt', success: true });
        send({ type: 'message_end', message: { role: 'assistant', content: 'TRAILING_OK' } });
        process.stdout.write(Buffer.from(JSON.stringify({ type: 'agent_settled' }), 'utf8'));
        process.exit(0);
      }
      send({ id: cmd.id, type: 'response', command: 'prompt', success: true, data: { disposition: 'started' } });
      if (mode === 'hang-graceful-abort' || mode === 'stubborn-timeout') {
        workTimer = setTimeout(() => { send({ type: 'agent_settled' }); }, 60000);
        continue;
      }
      const finish = () => {
        if (recordFile) {
          fs.appendFileSync(recordFile, JSON.stringify({ event: 'settled', pid: process.pid, ts: Date.now() }) + '\\n');
        }
        if (fenceStoreFile && fenceIssue) {
          const st = JSON.parse(fs.readFileSync(fenceStoreFile, 'utf8'));
          st[fenceIssue] = { actor: 'hijacker@host/other', driver: null, epoch: 99 };
          fs.writeFileSync(fenceStoreFile, JSON.stringify(st, null, 2));
        }
        send({ type: 'extension_ui_request', id: 'ui-1', method: 'confirm', title: 'headless?' });
        const laneMatch = String(cmd.message || '').match(/Review lane:\\s*([a-z-]+)/i);
        const text = laneMatch
          ? \`# Review (\${laneMatch[1]})\\nChecked diff\\u2028clean\\u2029ok\\nratchet-candidate: \${laneMatch[1]}-guard -> add static check\\n\`
          : \`PR_READY\\u2028branch-ok\\u2029cwd=\${process.cwd()}\`;
        send({ type: 'message_end', message: { role: 'assistant', content: [{ type: 'text', text }] } });
        send({ type: 'agent_end', messages: [] });
        send({ type: 'agent_settled' });
      };
      if (delayMs > 0) workTimer = setTimeout(finish, delayMs);
      else finish();
    } else if (cmd.type === 'abort') {
      abortReceived = true;
      send({ id: cmd.id, type: 'response', command: 'abort', success: true });
      if (mode === 'hang-graceful-abort' || mode === 'prompt-error') {
        if (workTimer) clearTimeout(workTimer);
        send({ type: 'agent_settled', aborted: true });
        process.exit(0);
      }
    }
  }
});

process.stdin.on('end', () => {
  if (mode !== 'stubborn-timeout' && mode !== 'hang-graceful-abort') process.exit(0);
  if (abortReceived && mode === 'hang-graceful-abort') process.exit(0);
});
`,
      { mode: 0o644 },
    );
    fs.writeFileSync(fakePiPath, `#!/bin/bash\nexec node ${JSON.stringify(fakePiScript)} "$@"\n`, { mode: 0o755 });

    // Deterministic fake `ticket.sh` speaking strict --json contract
    const fakeTicketScript = path.join(binDir, 'fake-ticket.mjs');
    const fakeTicketSh = path.join(binDir, 'ticket.sh');
    const claimStoreFile = path.join(stateDir, 'claims.json');
    const ticketLogFile = path.join(stateDir, 'ticket-calls.jsonl');
    fs.writeFileSync(claimStoreFile, '{}');
    fs.writeFileSync(
      fakeTicketScript,
      `import fs from 'node:fs';

const storePath = ${JSON.stringify(claimStoreFile)};
const logPath = ${JSON.stringify(ticketLogFile)};
const args = process.argv.slice(2);
const cmd = args[0];
const issue = args[1];
const wantsJson = args.includes('--json');

const getFlag = (flag) => {
  for (let i = 0; i < args.length; i += 1) {
    if (args[i] === flag && i + 1 < args.length) return args[i + 1];
    if (args[i].startsWith(flag + '=')) return args[i].slice(flag.length + 1);
  }
  return undefined;
};

fs.appendFileSync(logPath, JSON.stringify({ cmd, issue, wantsJson, args }) + '\\n');
const store = JSON.parse(fs.readFileSync(storePath, 'utf8'));
const save = () => fs.writeFileSync(storePath, JSON.stringify(store, null, 2));

if (cmd === 'claim') {
  if (process.env.FAKE_TICKET_MALFORMED_JSON === issue) {
    process.stdout.write('claimed #' + issue + ' prose not json\\n');
    process.exit(0);
  }
  if (process.env.FAKE_TICKET_TRANSPORT_ERR === issue) {
    process.stderr.write('ticket: transport outage\\n');
    process.exit(4);
  }
  const actor = getFlag('--actor') || 'unknown';
  const driver = getFlag('--driver') || null;
  const cur = store[issue];
  if (cur && cur.actor !== actor) {
    process.stderr.write(\`ticket: #\${issue} already claimed by \${cur.actor}\\n\`);
    process.exit(3);
  }
  const epoch = cur ? cur.epoch + 1 : 1;
  store[issue] = { actor, driver, epoch, expires_at: '2099-01-01T00:00:00Z' };
  save();
  if (wantsJson) {
    process.stdout.write(JSON.stringify({
      action: 'claim', status: 'claimed', issue: Number(issue),
      actor, actor_type: 'agent', driver, lease_epoch: epoch,
      expires_at: '2099-01-01T00:00:00Z', branch: 'main',
    }) + '\\n');
  } else {
    process.stdout.write(\`claimed #\${issue} actor=\${actor} type=agent epoch=\${epoch} expires=2099-01-01T00:00:00Z\\n\`);
  }
  process.exit(0);
}

if (cmd === 'verify') {
  const actor = getFlag('--actor') || 'unknown';
  const cur = store[issue];
  if (!cur) {
    process.stderr.write(\`ticket: #\${issue} unclaimed\\n\`);
    process.exit(3);
  }
  if (cur.actor !== actor) {
    process.stderr.write(\`ticket: #\${issue} fenced (owned by \${cur.actor}, epoch=\${cur.epoch})\\n\`);
    process.exit(5);
  }
  if (wantsJson) {
    process.stdout.write(JSON.stringify({
      action: 'verify', status: 'ok', issue: Number(issue),
      actor, actor_type: 'agent', driver: cur.driver, lease_epoch: cur.epoch,
      expires_at: cur.expires_at, branch: 'main',
    }) + '\\n');
  } else {
    process.stdout.write(\`verify OK #\${issue} actor=\${actor} epoch=\${cur.epoch}\\n\`);
  }
  process.exit(0);
}

if (cmd === 'handoff') {
  if (process.env.FAKE_TICKET_HANDOFF_FAIL === issue) {
    const code = Number(process.env.FAKE_TICKET_HANDOFF_FAIL_CODE || '5');
    process.stderr.write(\`ticket: handoff failed (exit \${code})\\n\`);
    process.exit(code);
  }
  const driver = getFlag('--driver') || '';
  const to = getFlag('--to') || '';
  const cur = store[issue];
  if (!cur) {
    process.stderr.write(\`ticket: #\${issue} unclaimed\\n\`);
    process.exit(3);
  }
  if (cur.driver !== driver) {
    process.stderr.write(\`ticket: #\${issue} driver mismatch\\n\`);
    process.exit(5);
  }
  const from = cur.actor;
  cur.actor = to;
  cur.epoch += 1;
  save();
  if (wantsJson) {
    process.stdout.write(JSON.stringify({
      action: 'handoff', status: 'handed_off', issue: Number(issue),
      from_actor: from, to_actor: to, actor: to, actor_type: 'agent',
      driver, lease_epoch: cur.epoch, expires_at: cur.expires_at, branch: 'main',
    }) + '\\n');
  } else {
    process.stdout.write(\`handed off #\${issue} from=\${from} to=\${to} driver=\${driver} epoch=\${cur.epoch} expires=\${cur.expires_at}\\n\`);
  }
  process.exit(0);
}

if (cmd === 'release') {
  const actor = getFlag('--actor') || '';
  const cur = store[issue];
  const epoch = cur ? cur.epoch : 1;
  const exp = cur ? cur.expires_at : null;
  if (cur && cur.actor === actor) {
    delete store[issue];
    save();
  }
  if (wantsJson) {
    process.stdout.write(JSON.stringify({
      action: 'release', status: 'released', issue: Number(issue),
      actor: cur ? cur.actor : actor, actor_type: 'agent', driver: cur ? cur.driver : null,
      lease_epoch: epoch, expires_at: exp, branch: 'main',
    }) + '\\n');
  } else {
    process.stdout.write(\`released #\${issue}\\n\`);
  }
  process.exit(0);
}

if (cmd === 'survey') {
  const fixturePath = process.env.FAKE_TICKET_SURVEY_FILE;
  if (fixturePath && fs.existsSync(fixturePath)) {
    process.stdout.write(fs.readFileSync(fixturePath, 'utf8'));
  } else {
    process.stdout.write(JSON.stringify({ login: 'testuser', issues: [], prs: [] }) + '\\n');
  }
  process.exit(0);
}

process.stderr.write(\`unknown ticket.sh command: \${cmd}\\n\`);
process.exit(2);
`,
      { mode: 0o644 },
    );
    fs.writeFileSync(fakeTicketSh, `#!/bin/bash\nexec node ${JSON.stringify(fakeTicketScript)} "$@"\n`, { mode: 0o755 });

    // 1. Happy path dispatchTicket with Mode 2 --json handoff + INV-1 checks
    const record1 = path.join(stateDir, 'pi-record-1.jsonl');
    const runtime1 = createSubagentRuntime({
      piBin: fakePiPath,
      ticketScriptPath: fakeTicketSh,
      guardExtensionPath: guardExtPath,
      subagentExtensionPath: subagentExtPath,
      env: { ...process.env, OWO_SESSION_ID: 'driver-sess-must-not-leak' },
    });

    const res1 = await dispatchTicket(
      {
        issue: 101,
        slug: 'alpha-fix',
        tier: 'Research',
        ownedFiles: ['src/alpha.ts'],
        repoPath: repoDir,
        worktreesRoot,
        scratchpadRoot,
        driverActor: 'tester@host/driver1',
        workerActor: 'tester@host/worker101',
        branchHandle: 'tester',
        baseRef: 'main',
        skipFetch: true,
        handoffToDriver: true,
        extraEnv: {
          FAKE_PI_RECORD: record1,
          OWO_PI_SUBAGENT: '0',
          OWO_ACTOR_TYPE: 'human',
          OWO_SESSION_ID: 'injected-must-not-leak',
        },
      },
      runtime1,
    );
    assert.equal(res1.ok, true, JSON.stringify(res1));
    assert.equal(res1.thinking, 'high');
    assert.equal(res1.branch, 'tester/101-alpha-fix');
    assert.equal(res1.claim?.epoch, 1);
    assert.equal(res1.handoff?.ok, true);
    assert.equal(res1.handoff?.epoch, 2);
    assert.equal(JSON.parse(fs.readFileSync(claimStoreFile, 'utf8'))['101'].actor, 'tester@host/driver1');

    // Verify all ticket.sh claim/verify/handoff calls passed --json
    const calls1 = fs.readFileSync(ticketLogFile, 'utf8').trim().split('\n').map((l) => JSON.parse(l));
    for (const c of calls1.filter((x) => x.issue === '101')) {
      assert.equal(c.wantsJson, true, `expected --json on ticket.sh ${c.cmd}`);
    }

    const piRec1 = fs.readFileSync(record1, 'utf8').trim().split('\n').map((l) => JSON.parse(l));
    assert.equal(piRec1[0].OWO_PI_SUBAGENT, '1');
    assert.equal(piRec1[0].OWO_PI_SUBAGENT_DEPTH, '1');
    assert.equal(piRec1[0].OWO_ACTOR_TYPE, 'agent');
    assert.equal(piRec1[0].OWO_SESSION_ID, null);
    assert.ok(piRec1[0].args.includes('--mode'));
    assert.ok(piRec1[0].args.includes('rpc'));
    assert.ok(piRec1[0].args.includes('--no-session'));
    assert.ok(piRec1[0].args.includes('--no-extensions'));
    const thinkingIdx1 = piRec1[0].args.indexOf('--thinking');
    assert.equal(piRec1[0].args[thinkingIdx1 + 1], 'high');
    assert.equal(fs.realpathSync(piRec1[0].cwd), fs.realpathSync(res1.worktreePath));
    const extIndices1 = piRec1[0].args.map((a, idx) => (a === '--extension' ? piRec1[0].args[idx + 1] : null)).filter(Boolean);
    assert.deepEqual(extIndices1, [guardExtPath, subagentExtPath]);
    execFileSync('git', ['-C', repoDir, 'worktree', 'remove', '--force', res1.worktreePath]);

    // 2. Malformed non-JSON output from ticket.sh claim fails closed (zero worktree / zero Pi side effects)
    const recordMalformed = path.join(stateDir, 'pi-record-malformed.jsonl');
    const runtimeMalformed = createSubagentRuntime({
      piBin: fakePiPath,
      ticketScriptPath: fakeTicketSh,
      guardExtensionPath: guardExtPath,
      subagentExtensionPath: subagentExtPath,
      env: { ...process.env, FAKE_TICKET_MALFORMED_JSON: '112' },
    });
    const resMalformed = await dispatchTicket(
      {
        issue: 112,
        slug: 'malformed-claim',
        tier: 'Small',
        ownedFiles: ['src/m.ts'],
        repoPath: repoDir,
        worktreesRoot,
        scratchpadRoot,
        driverActor: 'tester@host/driver1',
        workerActor: 'tester@host/worker112',
        branchHandle: 'tester',
        baseRef: 'main',
        skipFetch: true,
        extraEnv: { FAKE_PI_RECORD: recordMalformed },
      },
      runtimeMalformed,
    );
    assert.equal(resMalformed.ok, false);
    assert.equal(resMalformed.status, 'failed');
    assert.equal(resMalformed.code, 'CLAIM_ERROR');
    assert.match(resMalformed.error, /invalid JSON/i);
    assert.equal(fs.existsSync(recordMalformed), false, 'malformed claim must not spawn Pi');
    assert.equal(fs.existsSync(path.join(worktreesRoot, 'repo-112-malformed-claim')), false, 'malformed claim must not create worktree');

    // 3. Claim conflict, transport error, mid-run verify fencing, failed handoff, and FILE_COLLISION
    const foreignClaims = JSON.parse(fs.readFileSync(claimStoreFile, 'utf8'));
    foreignClaims['102'] = { actor: 'other@host/foreign', driver: null, epoch: 1, expires_at: '2099-01-01T00:00:00Z' };
    fs.writeFileSync(claimStoreFile, JSON.stringify(foreignClaims));

    const recordConflict = path.join(stateDir, 'pi-record-conflict.jsonl');
    const resConflict = await dispatchTicket(
      {
        issue: 102,
        slug: 'conflict-case',
        tier: 'Small',
        ownedFiles: ['src/conflict.ts'],
        repoPath: repoDir,
        worktreesRoot,
        scratchpadRoot,
        driverActor: 'tester@host/driver1',
        workerActor: 'tester@host/worker102',
        branchHandle: 'tester',
        baseRef: 'main',
        skipFetch: true,
        extraEnv: { FAKE_PI_RECORD: recordConflict },
      },
      runtime1,
    );
    assert.equal(resConflict.status, 'claim_conflict');
    assert.equal(resConflict.code, 'CLAIM_CONFLICT');
    assert.equal(fs.existsSync(recordConflict), false, 'claim conflict must not spawn Pi');
    assert.equal(fs.existsSync(path.join(worktreesRoot, 'repo-102-conflict-case')), false, 'claim conflict must not create worktree');

    const runtimeErr = createSubagentRuntime({
      piBin: fakePiPath,
      ticketScriptPath: fakeTicketSh,
      guardExtensionPath: guardExtPath,
      subagentExtensionPath: subagentExtPath,
      env: { ...process.env, FAKE_TICKET_TRANSPORT_ERR: '105' },
    });
    const resClaimErr = await dispatchTicket(
      {
        issue: 105,
        slug: 'transport-err',
        tier: 'Small',
        ownedFiles: ['src/e.ts'],
        repoPath: repoDir,
        worktreesRoot,
        scratchpadRoot,
        driverActor: 'tester@host/driver1',
        workerActor: 'tester@host/worker105',
        branchHandle: 'tester',
        baseRef: 'main',
        skipFetch: true,
      },
      runtimeErr,
    );
    assert.equal(resClaimErr.status, 'failed');
    assert.equal(resClaimErr.code, 'CLAIM_ERROR');

    const logLinesBeforeFence = fs.readFileSync(ticketLogFile, 'utf8').trim().split('\n').length;
    const resFenced = await dispatchTicket(
      {
        issue: 106,
        slug: 'fenced-midrun',
        tier: 'Small',
        ownedFiles: ['src/fence.ts'],
        repoPath: repoDir,
        worktreesRoot,
        scratchpadRoot,
        driverActor: 'tester@host/driver1',
        workerActor: 'tester@host/worker106',
        branchHandle: 'tester',
        baseRef: 'main',
        skipFetch: true,
        handoffToDriver: true,
        extraEnv: { FAKE_PI_FENCE_STORE: claimStoreFile, FAKE_PI_FENCE_ISSUE: '106' },
      },
      runtime1,
    );
    assert.equal(resFenced.status, 'fenced');
    assert.equal(fs.existsSync(resFenced.worktreePath), false);
    assert.equal(JSON.parse(fs.readFileSync(claimStoreFile, 'utf8'))['106'].actor, 'hijacker@host/other');
    const logAfterFence = fs.readFileSync(ticketLogFile, 'utf8').trim().split('\n').slice(logLinesBeforeFence).map((l) => JSON.parse(l));
    assert.equal(logAfterFence.some((c) => c.cmd === 'release' && c.issue === '106'), false);

    const runtimeHandoffFail = createSubagentRuntime({
      piBin: fakePiPath,
      ticketScriptPath: fakeTicketSh,
      guardExtensionPath: guardExtPath,
      subagentExtensionPath: subagentExtPath,
      env: { ...process.env, FAKE_TICKET_HANDOFF_FAIL: '107' },
    });
    const resHandoffFail = await dispatchTicket(
      {
        issue: 107,
        slug: 'handoff-fail',
        tier: 'Small',
        ownedFiles: ['src/hf.ts'],
        repoPath: repoDir,
        worktreesRoot,
        scratchpadRoot,
        driverActor: 'tester@host/driver1',
        workerActor: 'tester@host/worker107',
        branchHandle: 'tester',
        baseRef: 'main',
        skipFetch: true,
        handoffToDriver: true,
      },
      runtimeHandoffFail,
    );
    assert.equal(resHandoffFail.status, 'fenced');
    assert.equal(fs.existsSync(resHandoffFail.worktreePath), false);

    const resCollision = await dispatchTicket(
      {
        issue: 108,
        slug: 'colliding-live',
        tier: 'Small',
        ownedFiles: ['src/busy.ts'],
        activeTickets: [{ issue: 99, branch: 'tester/99-busy', ownedFiles: ['src/busy.ts'] }],
        repoPath: repoDir,
        worktreesRoot,
        scratchpadRoot,
        driverActor: 'tester@host/driver1',
        workerActor: 'tester@host/worker108',
        branchHandle: 'tester',
        baseRef: 'main',
        skipFetch: true,
      },
      runtime1,
    );
    assert.equal(resCollision.status, 'collision');
    assert.equal(resCollision.code, 'FILE_COLLISION');
    assert.deepEqual(resCollision.collidingWithIssues, [99]);

    // 4. Security & RPC protocol fail-closed checks (including symlinked guard-bridge.mjs)
    const symlinkGuard = path.join(stateDir, 'symlink-guard.ts');
    fs.symlinkSync(guardExtPath, symlinkGuard);
    await assert.rejects(
      () => runPiRpcSession(
        { prompt: 'test', cwd: repoDir, thinking: 'low' },
        createSubagentRuntime({ piBin: fakePiPath, ticketScriptPath: fakeTicketSh, guardExtensionPath: symlinkGuard, subagentExtensionPath: subagentExtPath }),
      ),
      /GUARD_UNAVAILABLE|symlink/i,
    );

    const poisonedBundleRoot = path.join(stateDir, 'poisoned-guard-bundle');
    fs.mkdirSync(path.join(poisonedBundleRoot, '.pi', 'extensions'), { recursive: true });
    fs.mkdirSync(path.join(poisonedBundleRoot, 'scripts', 'lib', 'js'), { recursive: true });
    const bundleGuardCopy = path.join(poisonedBundleRoot, '.pi', 'extensions', 'owo-guard.ts');
    fs.copyFileSync(guardExtPath, bundleGuardCopy);
    fs.symlinkSync(path.join(currentDir, 'guard-bridge.mjs'), path.join(poisonedBundleRoot, 'scripts', 'lib', 'js', 'guard-bridge.mjs'));
    fs.copyFileSync(path.join(currentDir, 'runtime-helpers.mjs'), path.join(poisonedBundleRoot, 'scripts', 'lib', 'js', 'runtime-helpers.mjs'));
    await assert.rejects(
      () => runPiRpcSession(
        { prompt: 'test', cwd: repoDir, thinking: 'low' },
        createSubagentRuntime({ piBin: fakePiPath, ticketScriptPath: fakeTicketSh, guardExtensionPath: bundleGuardCopy, subagentExtensionPath: subagentExtPath }),
      ),
      /GUARD_UNAVAILABLE|symlink/i,
    );

    const poisonedSubagentRoot = path.join(stateDir, 'poisoned-subagent-bundle');
    fs.mkdirSync(path.join(poisonedSubagentRoot, '.pi', 'extensions'), { recursive: true });
    fs.mkdirSync(path.join(poisonedSubagentRoot, 'scripts', 'lib', 'js'), { recursive: true });
    const bundleSubagentCopy = path.join(poisonedSubagentRoot, '.pi', 'extensions', 'owo-subagent.ts');
    fs.copyFileSync(subagentExtPath, bundleSubagentCopy);
    for (const helper of ['runtime-helpers.mjs', 'subagent-core.mjs', 'subagent-rpc.mjs', 'subagent-worktree.mjs', 'subagent-tracker.mjs']) {
      const dest = path.join(poisonedSubagentRoot, 'scripts', 'lib', 'js', helper);
      if (helper === 'subagent-core.mjs') {
        fs.symlinkSync(path.join(currentDir, helper), dest);
      } else {
        fs.copyFileSync(path.join(currentDir, helper), dest);
      }
    }
    await assert.rejects(
      () => runPiRpcSession(
        { prompt: 'test', cwd: repoDir, thinking: 'low' },
        createSubagentRuntime({
          piBin: fakePiPath,
          ticketScriptPath: fakeTicketSh,
          guardExtensionPath: guardExtPath,
          subagentExtensionPath: bundleSubagentCopy,
        }),
      ),
      /GUARD_UNAVAILABLE|symlink/i,
    );
    const rpcMod = await import(pathToFileURL(path.join(currentDir, 'subagent-rpc.mjs')).href);
    assert.equal(typeof rpcMod.verifySubagentExtensionBundle, 'function');
    assert.equal(typeof rpcMod.verifyRegularExtensionFile, 'function');
    assert.equal(typeof rpcMod.verifyGuardExtensionBundle, 'function');

    const guardedHome = path.join(subRoot, 'guarded-home');
    const guardedOwo = path.join(guardedHome, '.owo');
    fs.mkdirSync(path.join(guardedHome, '.ssh'), { recursive: true });
    fs.mkdirSync(path.join(guardedOwo, 'repos'), { recursive: true });
    const pathGuardRuntime = createSubagentRuntime({
      piBin: fakePiPath,
      ticketScriptPath: fakeTicketSh,
      guardExtensionPath: guardExtPath,
      subagentExtensionPath: subagentExtPath,
      env: { ...process.env, HOME: guardedHome, OWO_HOME: guardedOwo },
    });
    for (const badDir of [repoRoot, path.join(guardedOwo, 'repos'), path.join(guardedHome, '.ssh')]) {
      await assert.rejects(
        () => runReviewFanout({ issue: 109, slug: 'bad-dir', workdir: repoDir, scratchpadRoot: badDir, baseRef: 'main' }, pathGuardRuntime),
        /RULE-036|RULE-039|refusing/i,
      );
    }

    const promptErrRpc = await runPiRpcSession({ prompt: 'test', cwd: repoDir, thinking: 'low', extraEnv: { FAKE_PI_MODE: 'prompt-error' } }, runtime1);
    assert.equal(promptErrRpc.status, 'failed');
    assert.equal(promptErrRpc.errorCode, 'RPC_COMMAND_FAILED');
    assert.match(promptErrRpc.error, /bad model rejected/);

    const malformedRpc = await runPiRpcSession({ prompt: 'test', cwd: repoDir, thinking: 'low', extraEnv: { FAKE_PI_MODE: 'malformed-jsonl' } }, runtime1);
    assert.equal(malformedRpc.errorCode, 'RPC_PROTOCOL_ERROR');

    const noLfRpc = await runPiRpcSession({ prompt: 'test', cwd: repoDir, thinking: 'low', extraEnv: { FAKE_PI_MODE: 'no-trailing-lf' } }, runtime1);
    assert.equal(noLfRpc.ok, true);
    assert.equal(noLfRpc.finalText, 'TRAILING_OK');

    const depth1Runtime = createSubagentRuntime({ piBin: fakePiPath, ticketScriptPath: fakeTicketSh, guardExtensionPath: guardExtPath, subagentExtensionPath: subagentExtPath, currentDepth: 1 });
    await assert.rejects(() => dispatchTicket({ issue: 110, slug: 'nested', tier: 'Small', ownedFiles: ['a.ts'], repoPath: repoDir }, depth1Runtime), /RECURSION_BLOCKED|driver/i);
    const depth2Runtime = createSubagentRuntime({ piBin: fakePiPath, ticketScriptPath: fakeTicketSh, guardExtensionPath: guardExtPath, subagentExtensionPath: subagentExtPath, currentDepth: 2 });
    await assert.rejects(() => runReviewFanout({ issue: 110, slug: 'nested-rev', workdir: repoDir, scratchpadRoot, baseRef: 'main' }, depth2Runtime), /RECURSION_BLOCKED|depth/i);

    // 5. Graceful abort & bounded SIGTERM -> SIGKILL escalation
    const abortRecord = path.join(stateDir, 'pi-record-abort.jsonl');
    const abortPidFile = path.join(stateDir, 'abort.pid');
    const ac = new AbortController();
    const resAbort = await dispatchTicket(
      {
        issue: 103,
        slug: 'abort-case',
        tier: 'Small',
        ownedFiles: ['src/abort.ts'],
        repoPath: repoDir,
        worktreesRoot,
        scratchpadRoot,
        driverActor: 'tester@host/driver1',
        workerActor: 'tester@host/worker103',
        branchHandle: 'tester',
        baseRef: 'main',
        skipFetch: true,
        signal: ac.signal,
        abortGraceMs: 1500,
        termGraceMs: 500,
        onEvent: (ev) => { if (ev.type === 'response' && ev.command === 'prompt') ac.abort(); },
        extraEnv: { FAKE_PI_MODE: 'hang-graceful-abort', FAKE_PI_RECORD: abortRecord, FAKE_PI_PID_FILE: abortPidFile },
      },
      runtime1,
    );
    assert.equal(resAbort.code, 'WORKER_ABORTED');
    assert.equal(resAbort.rpc?.abortSent, true);
    assert.equal(resAbort.rpc?.escalatedSignal, null);
    assert.equal(fs.existsSync(resAbort.worktreePath), false);
    assert.equal(JSON.parse(fs.readFileSync(claimStoreFile, 'utf8'))['103'], undefined);
    const abortRecLines = fs.readFileSync(abortRecord, 'utf8').trim().split('\n').map((l) => JSON.parse(l));
    assert.ok(abortRecLines.some((r) => r.cmd?.type === 'abort'), 'graceful abort must deliver {"type":"abort"}');
    const abortPid = Number(fs.readFileSync(abortPidFile, 'utf8').trim());
    assert.throws(() => process.kill(abortPid, 0), /ESRCH/);

    const stubbornRecord = path.join(stateDir, 'pi-record-stubborn.jsonl');
    const stubbornPidFile = path.join(stateDir, 'stubborn.pid');
    const resTimeout = await dispatchTicket(
      {
        issue: 104,
        slug: 'timeout-case',
        tier: 'Standard',
        ownedFiles: ['src/timeout.ts'],
        repoPath: repoDir,
        worktreesRoot,
        scratchpadRoot,
        driverActor: 'tester@host/driver1',
        workerActor: 'tester@host/worker104',
        branchHandle: 'tester',
        baseRef: 'main',
        skipFetch: true,
        timeoutMs: 150,
        abortGraceMs: 120,
        termGraceMs: 120,
        extraEnv: { FAKE_PI_MODE: 'stubborn-timeout', FAKE_PI_RECORD: stubbornRecord, FAKE_PI_PID_FILE: stubbornPidFile },
      },
      runtime1,
    );
    assert.equal(resTimeout.code, 'WORKER_TIMED_OUT');
    assert.equal(resTimeout.rpc?.abortSent, true);
    assert.equal(resTimeout.rpc?.escalatedSignal, 'SIGKILL');
    assert.equal(fs.existsSync(resTimeout.worktreePath), false);
    assert.equal(JSON.parse(fs.readFileSync(claimStoreFile, 'utf8'))['104'], undefined);
    const wtListAfterTimeout = execFileSync('git', ['-C', repoDir, 'worktree', 'list', '--porcelain'], { encoding: 'utf8' });
    assert.ok(!wtListAfterTimeout.includes('104-timeout-case'));
    const stubbornPid = Number(fs.readFileSync(stubbornPidFile, 'utf8').trim());
    assert.throws(() => process.kill(stubbornPid, 0), /ESRCH/);
    const stubbornEvents = fs.readFileSync(stubbornRecord, 'utf8').trim().split('\n').map((l) => JSON.parse(l));
    assert.ok(stubbornEvents.some((ev) => ev.event === 'sigterm_ignored'));

    // 6. Continuous DAG refill + AbortSignal worker draining + surveyGitHubTickets
    const timeline = [];
    let surveyCalls = 0;
    const fakeTickets = [
      { issue: 201, slug: 'slow', tier: 'Standard', ownedFiles: ['src/slow.ts'], delayMs: 450 },
      { issue: 202, slug: 'fast', tier: 'Small', ownedFiles: ['src/shared.ts'], delayMs: 60 },
      { issue: 203, slug: 'collides-fast', tier: 'Small', ownedFiles: ['src/shared.ts'], delayMs: 60 },
      { issue: 204, slug: 'ext-active', tier: 'Small', ownedFiles: ['src/ext-busy.ts'], delayMs: 30 },
    ];
    const completedSet = new Set();
    const handoffOrder = [];
    runtime1.activeSlots.set(999, { issue: 999, ownedFiles: ['src/ext-busy.ts'] });
    const driveResult = await runDriveLoop(
      {
        maxConcurrency: 3,
        survey: async () => { surveyCalls += 1; return fakeTickets.filter((t) => !completedSet.has(t.issue)); },
        dispatch: async (ticket) => {
          timeline.push({ issue: ticket.issue, event: 'start', at: Date.now() });
          await new Promise((r) => setTimeout(r, ticket.delayMs));
          timeline.push({ issue: ticket.issue, event: 'end', at: Date.now() });
          completedSet.add(ticket.issue);
          return { ok: true, status: 'pr_ready', issue: ticket.issue };
        },
        onHandoff: async (ticket) => {
          handoffOrder.push(ticket.issue);
          if (ticket.issue === 203) throw new Error('simulated handoff failure');
        },
      },
      runtime1,
    );
    runtime1.activeSlots.delete(999);
    assert.equal(driveResult.completed.length, 2);
    assert.deepEqual(driveResult.failed.map((f) => f.issue), [203]);
    assert.deepEqual(driveResult.held.map((h) => h.issue), [204]);
    assert.deepEqual(handoffOrder, [202, 203, 201]);
    const startOf = (n) => timeline.find((e) => e.issue === n && e.event === 'start').at;
    const endOf = (n) => timeline.find((e) => e.issue === n && e.event === 'end').at;
    assert.ok(startOf(203) >= endOf(202));
    assert.ok(startOf(203) < endOf(201));
    assert.ok(surveyCalls >= 2);

    // AbortSignal in runDriveLoop drains active workers cleanly
    const driveAbortAc = new AbortController();
    let drainedWorker = false;
    const abortedDrive = await runDriveLoop(
      {
        maxConcurrency: 2,
        signal: driveAbortAc.signal,
        survey: async () => [{ issue: 250, slug: 'abortable', tier: 'Small', ownedFiles: ['src/a250.ts'] }],
        dispatch: async () => {
          setTimeout(() => driveAbortAc.abort(), 30);
          await new Promise((r) => setTimeout(r, 90));
          drainedWorker = true;
          return { ok: false, status: 'aborted' };
        },
      },
      runtime1,
    );
    assert.equal(abortedDrive.aborted, true);
    assert.equal(drainedWorker, true);
    assert.deepEqual(abortedDrive.failed.map((f) => f.issue), [250]);

    const surveyFixtureFile = path.join(stateDir, 'survey-fixture.json');
    fs.writeFileSync(
      surveyFixtureFile,
      JSON.stringify({
        login: 'testuser',
        actor: 'tester@host/driver1',
        scope: 'authored',
        issues: [
          { number: 301, title: 'Human gated', labels: ['ready-for-human'], blocked: true, claim: null },
          { number: 302, title: 'Active claim', labels: [], blocked: false, claim: { actor: 'tester@host/w', expired: false } },
          { number: 303, title: 'Expired claim reclaimable', labels: [], blocked: false, claim: { actor: 'old@host/w', expired: true } },
          { number: 304, title: 'Blocked by open dep', labels: [], blocked: false, claim: null },
        ],
        prs: [],
      }),
    );
    const ghLogFile = path.join(stateDir, 'gh-survey.log');
    fs.writeFileSync(
      path.join(binDir, 'gh'),
      `#!/bin/bash
printf '%s\\n' "$*" >> ${JSON.stringify(ghLogFile)}
if [ "$1" = "issue" ] && [ "$2" = "view" ]; then
  if [ "\${FAKE_GH_FAIL:-}" = "1" ]; then echo "gh down" >&2; exit 1; fi
  node -e 'console.log(JSON.stringify({body: "Tier: Small\\n## Owned Files\\n- \`src/f" + process.argv[1] + ".ts\`\\n", title: "T" + process.argv[1]}))' "$3"
  exit 0
fi
if [ "$1" = "api" ]; then
  if [[ "$2" == *"/issues/304/dependencies/blocked_by" ]]; then
    printf '[{"number":303,"state":"open"}]\\n'
  else
    printf '[]\\n'
  fi
  exit 0
fi
exit 0
`,
      { mode: 0o755 },
    );
    const surveyRuntime = createSubagentRuntime({
      piBin: fakePiPath,
      ticketScriptPath: fakeTicketSh,
      guardExtensionPath: guardExtPath,
      subagentExtensionPath: subagentExtPath,
      env: { ...process.env, PATH: `${binDir}:${process.env.PATH || ''}`, FAKE_TICKET_SURVEY_FILE: surveyFixtureFile },
    });
    const surveyed = await surveyGitHubTickets(surveyRuntime, repoDir, { repo: 'o/r', includeOthers: false });
    assert.deepEqual(surveyed.map((c) => c.issue), [303, 304]);
    assert.deepEqual(surveyed[0].ownedFiles, ['src/f303.ts']);
    assert.deepEqual(surveyed[1].blockers, [303]);

    // skipIssues avoids redundant gh queries for already-attempted issues
    fs.writeFileSync(ghLogFile, '');
    const surveyedSkipped = await surveyGitHubTickets(surveyRuntime, repoDir, {
      repo: 'o/r',
      includeOthers: false,
      skipIssues: new Set([303]),
    });
    assert.deepEqual(surveyedSkipped.map((c) => c.issue), [304]);
    assert.ok(!fs.readFileSync(ghLogFile, 'utf8').includes('303'));

    await assert.rejects(
      () => surveyGitHubTickets(
        createSubagentRuntime({
          piBin: fakePiPath,
          ticketScriptPath: fakeTicketSh,
          guardExtensionPath: guardExtPath,
          subagentExtensionPath: subagentExtPath,
          env: { ...process.env, PATH: `${binDir}:${process.env.PATH || ''}`, FAKE_TICKET_SURVEY_FILE: surveyFixtureFile, FAKE_GH_FAIL: '1' },
        }),
        repoDir,
        { repo: 'o/r', includeOthers: false },
      ),
      /RULE-018|failed/,
    );

    // 7. Step-4 4-way parallel review fan-out + symlink escape rejection
    const reviewRecord = path.join(stateDir, 'pi-review-record.jsonl');
    const reviewStartTs = Date.now();
    const reviewRes = await runReviewFanout(
      {
        issue: 187,
        slug: 'pi-subagent-runner',
        tier: 'Standard',
        workdir: repoDir,
        scratchpadRoot,
        baseRef: 'main',
        planSummary: 'Add Pi RPC subagent runner',
        extraEnv: { FAKE_PI_RECORD: reviewRecord, FAKE_PI_DELAY_MS: '150' },
      },
      runtime1,
    );
    const reviewElapsed = Date.now() - reviewStartTs;
    assert.equal(reviewRes.ok, true);
    assert.equal(reviewRes.lanes.length, 4);
    assert.ok(reviewElapsed < 5000, `parallel review took ${reviewElapsed}ms`);
    const expectedReviewDir = fs.realpathSync(path.join(scratchpadRoot, '187-pi-subagent-runner', 'reviews'));
    assert.equal(reviewRes.reviewsDir, expectedReviewDir);
    for (const fname of ['01-correctness.md', '02-spec-standards.md', '03-smallest-fix.md', '04-blast-radius.md']) {
      const body = fs.readFileSync(path.join(expectedReviewDir, fname), 'utf8');
      assert.ok(!body.includes('\n\n\n---'));
      assert.ok(body.includes('ratchet-candidate:'));
      assert.ok(body.includes('clean'));
    }
    assert.equal(reviewRes.ratchetLines.length, 4);

    const reviewRecs = fs.readFileSync(reviewRecord, 'utf8').trim().split('\n').map((l) => JSON.parse(l));
    const reviewPrompts = reviewRecs.filter((r) => r.cmd?.type === 'prompt');
    const reviewUiCancels = reviewRecs.filter((r) => r.cmd?.type === 'extension_ui_response' && r.cmd?.cancelled === true);
    const reviewSettled = reviewRecs.filter((r) => r.event === 'settled');
    assert.equal(reviewPrompts.length, 4);
    assert.equal(reviewSettled.length, 4);
    const latestPromptTs = Math.max(...reviewPrompts.map((r) => r.ts));
    const earliestSettledTs = Math.min(...reviewSettled.map((r) => r.ts));
    assert.ok(
      latestPromptTs < earliestSettledTs,
      `parallel review lanes did not overlap: latest prompt ${latestPromptTs}, earliest settle ${earliestSettledTs}`,
    );
    assert.equal(reviewUiCancels.length, 4, 'headless depth-2 review workers must cancel extension_ui_request');
    for (const r of reviewPrompts) {
      assert.equal(r.OWO_PI_SUBAGENT, '1');
      assert.equal(r.OWO_PI_SUBAGENT_DEPTH, '2');
      assert.equal(r.OWO_ACTOR_TYPE, 'agent');
      assert.equal(r.OWO_SESSION_ID, null);
      assert.ok(r.args.includes('--no-extensions'));
      const tIdx = r.args.indexOf('--thinking');
      assert.equal(r.args[tIdx + 1], 'medium');
      const exts = r.args.map((a, idx) => (a === '--extension' ? r.args[idx + 1] : null)).filter(Boolean);
      assert.deepEqual(exts, [guardExtPath]);
    }

    const outsideDir = path.join(subRoot, 'outside-escape');
    fs.mkdirSync(outsideDir, { recursive: true });
    fs.symlinkSync(outsideDir, path.join(scratchpadRoot, '199-escape'));
    await assert.rejects(
      () => runReviewFanout({ issue: 199, slug: 'escape', workdir: repoDir, scratchpadRoot, baseRef: 'main' }, runtime1),
      /symlink|outside|escapes/i,
    );

    // 8. Depth-gated registration, tool execute wrappers, /owo-drive validation & failed-handoff cleanup, session_shutdown reaping
    const registerWithRuntime = (rt) => {
      const tools = Object.create(null);
      const commands = Object.create(null);
      const events = Object.create(null);
      mod.default({
        registerTool(def) { tools[def.name] = def; },
        registerCommand(name, opts) { commands[name] = opts; },
        on(ev, fn) { events[ev] = fn; },
      }, rt);
      return { tools, commands, events };
    };

    const d0 = registerWithRuntime(runtime1);
    const d1 = registerWithRuntime(depth1Runtime);
    const d2 = registerWithRuntime(depth2Runtime);
    assert.deepEqual(Object.keys(d0.tools).sort(), ['owo_dispatch_ticket', 'owo_review_fanout']);
    assert.deepEqual(Object.keys(d0.commands), ['owo-drive']);
    assert.deepEqual(Object.keys(d1.tools), ['owo_review_fanout']);
    assert.deepEqual(Object.keys(d1.commands), []);
    assert.deepEqual(Object.keys(d2.tools), []);
    assert.deepEqual(Object.keys(d2.commands), []);

    const toolDispatchRes = await d0.tools.owo_dispatch_ticket.execute(
      'call-1',
      {
        issue: 111,
        slug: 'tool-exec',
        tier: 'Small',
        owned_files: ['src/tool.ts'],
        repo_path: repoDir,
        worktrees_root: worktreesRoot,
        scratchpad_root: scratchpadRoot,
        branch_handle: 'tester',
        base_ref: 'main',
        skip_fetch: true,
        handoff_to_driver: true,
      },
      undefined,
      undefined,
      { cwd: repoDir },
    );
    assert.equal(toolDispatchRes.isError, false);
    const toolDispatchBody = JSON.parse(toolDispatchRes.content[0].text);
    assert.equal(toolDispatchBody.ok, true);
    assert.equal(toolDispatchBody.rpc.messages, undefined);
    execFileSync('git', ['-C', repoDir, 'worktree', 'remove', '--force', toolDispatchBody.worktreePath]);

    const toolReviewRes = await d0.tools.owo_review_fanout.execute(
      'call-2',
      { issue: 111, slug: 'tool-exec', tier: 'Small', workdir: repoDir, scratchpad_root: scratchpadRoot, base_ref: 'main', lanes: ['correctness'] },
      undefined,
      undefined,
      { cwd: repoDir },
    );
    assert.equal(toolReviewRes.isError, false);
    assert.equal(JSON.parse(toolReviewRes.content[0].text).lanes.length, 1);

    const driveNotices = [];
    await d0.commands['owo-drive'].handler('--unknown-flag', {
      cwd: repoDir,
      ui: { notify: (msg, level) => driveNotices.push({ msg, level }) },
    });
    assert.equal(driveNotices[0].level, 'warning');

    // Failed /owo-drive onHandoff (transport exit 4) must clean up orphan worktree, branch, and worker claim
    const driveCleanupSurveyFile = path.join(stateDir, 'drive-cleanup-survey.json');
    fs.writeFileSync(
      driveCleanupSurveyFile,
      JSON.stringify({
        login: 'testuser',
        issues: [{ number: 309, title: 'cleanup-case', labels: [], blocked: false, claim: null }],
        prs: [],
      }),
    );
    const driveCleanupRuntime = createSubagentRuntime({
      piBin: fakePiPath,
      ticketScriptPath: fakeTicketSh,
      guardExtensionPath: guardExtPath,
      subagentExtensionPath: subagentExtPath,
      env: {
        ...process.env,
        PATH: `${binDir}:${process.env.PATH || ''}`,
        OWO_HANDLE: 'tester',
        FAKE_TICKET_SURVEY_FILE: driveCleanupSurveyFile,
        FAKE_TICKET_HANDOFF_FAIL: '309',
        FAKE_TICKET_HANDOFF_FAIL_CODE: '4',
      },
    });
    const dCleanup = registerWithRuntime(driveCleanupRuntime);
    const cleanupNotices = [];
    await dCleanup.commands['owo-drive'].handler('--repo o/r --max-concurrency 1', {
      cwd: repoDir,
      ui: { notify: (msg, level) => cleanupNotices.push({ msg, level }) },
    });
    assert.ok(cleanupNotices.some((n) => n.msg.includes('failed=1')));
    const progressNotice = cleanupNotices.find((n) =>
      n.msg.includes('━━━━━━━━━━━━━━ Clean Slate Progress ━━━━━━━━━━━━━━'),
    );
    assert.ok(progressNotice, '/owo-drive must emit the ruled Clean Slate Progress block');
    const noticeLines = progressNotice.msg.split('\n');
    const noticeCells = noticeLines[1].slice(noticeLines[1].indexOf('[') + 1, noticeLines[1].indexOf(']'));
    assert.equal(noticeLines[0], '━━━━━━━━━━━━━━ Clean Slate Progress ━━━━━━━━━━━━━━');
    assert.equal([...noticeCells].length, 20, '/owo-drive progress bar must render 20 cells');
    assert.equal([...noticeCells].every((ch) => ['🟩', '🟦', '🟨', '⬜'].includes(ch)), true);
    assert.equal(noticeLines[3], 'Est Time: unknown');
    assert.equal(noticeLines[4], '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━');
    assert.equal(progressNotice.msg.includes('%'), false);
    assert.equal(progressNotice.msg.includes('│'), false);
    assert.equal(/[█▓▒░]/.test(progressNotice.msg), false);
    const expectedOrphanWt = path.join(path.dirname(repoDir), '.worktrees', 'repo-309-cleanup-case');
    assert.equal(fs.existsSync(expectedOrphanWt), false, 'failed /owo-drive handoff must remove orphan worktree');
    assert.equal(JSON.parse(fs.readFileSync(claimStoreFile, 'utf8'))['309'], undefined, 'non-fenced failed /owo-drive handoff must release worker claim');

    const shutdownPidFile = path.join(stateDir, 'shutdown.pid');
    let promptAckedResolve;
    const promptAcked = new Promise((res) => { promptAckedResolve = res; });
    const hangingPromise = runPiRpcSession(
      {
        prompt: 'stay alive until shutdown',
        cwd: repoDir,
        thinking: 'low',
        abortGraceMs: 1500,
        termGraceMs: 500,
        onEvent: (ev) => { if (ev.type === 'response' && ev.command === 'prompt') promptAckedResolve(); },
        extraEnv: { FAKE_PI_MODE: 'hang-graceful-abort', FAKE_PI_PID_FILE: shutdownPidFile },
      },
      runtime1,
    );
    await promptAcked;
    await d0.events.session_shutdown({}, { cwd: repoDir });
    const shutdownRes = await hangingPromise;
    assert.equal(shutdownRes.status, 'aborted');
    const shutdownPid = Number(fs.readFileSync(shutdownPidFile, 'utf8').trim());
    assert.throws(() => process.kill(shutdownPid, 0), /ESRCH/);
  });
});
