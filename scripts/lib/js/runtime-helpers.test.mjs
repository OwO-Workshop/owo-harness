import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { after, describe, it } from 'node:test';
import {
  CONTROL_OR_BIDI_RE,
  destroyChildStreams,
  isErrnoCode,
  isEsrchError,
  isExecutableFile,
  pathExistsOrSymlink,
  resolveOwoHome,
  runBoundedCommand,
  safeHomedir,
  stripTrailingSlashes,
  terminateProcessGroup,
} from './runtime-helpers.mjs';

const scratchDir = fs.mkdtempSync(path.join(os.tmpdir(), 'owo-runtime-helpers-'));
after(() => {
  fs.rmSync(scratchDir, { recursive: true, force: true });
});

describe('runtime-helpers', () => {
  it('strips trailing slashes while preserving root slash', () => {
    assert.equal(stripTrailingSlashes('/tmp/foo///'), '/tmp/foo');
    assert.equal(stripTrailingSlashes('/'), '/');
    assert.equal(stripTrailingSlashes('relative/'), 'relative');
  });

  it('detects errno codes and ESRCH error objects cleanly', () => {
    const esrch = Object.assign(new Error('kill ESRCH'), { code: 'ESRCH' });
    const eperm = Object.assign(new Error('kill EPERM'), { code: 'EPERM' });
    assert.equal(isEsrchError(esrch), true);
    assert.equal(isEsrchError(eperm), false);
    assert.equal(isEsrchError(null), false);
    assert.equal(isEsrchError('ESRCH'), false);
    assert.equal(isErrnoCode(eperm, 'EPERM'), true);
  });

  it('resolves HOME and OWO_HOME honoring explicit override, .owo, and legacy context', () => {
    const homeA = path.join(scratchDir, 'home-a');
    const homeB = path.join(scratchDir, 'home-b');
    const homeC = path.join(scratchDir, 'home-c');
    fs.mkdirSync(path.join(homeA, '.owo'), { recursive: true });
    fs.mkdirSync(path.join(homeB, 'context'), { recursive: true });
    fs.mkdirSync(homeC, { recursive: true });

    assert.equal(safeHomedir({ HOME: homeA }), homeA);
    assert.equal(resolveOwoHome({ OWO_HOME: `${homeA}/custom///`, HOME: homeA }), `${homeA}/custom`);
    assert.equal(resolveOwoHome({ HOME: homeA }), path.join(homeA, '.owo'));
    assert.equal(resolveOwoHome({ HOME: homeB }), path.join(homeB, 'context'));
    assert.equal(resolveOwoHome({ HOME: homeC }), path.join(homeC, '.owo'));
  });

  it('checks path existence (including broken symlinks) and executable files', () => {
    const filePath = path.join(scratchDir, 'script.sh');
    const brokenLink = path.join(scratchDir, 'broken-link');
    fs.writeFileSync(filePath, '#!/bin/sh\nexit 0\n', { mode: 0o644 });
    fs.symlinkSync(path.join(scratchDir, 'nonexistent'), brokenLink);

    assert.equal(pathExistsOrSymlink(filePath), true);
    assert.equal(pathExistsOrSymlink(brokenLink), true);
    assert.equal(pathExistsOrSymlink(path.join(scratchDir, 'missing')), false);

    assert.equal(isExecutableFile(filePath), false);
    fs.chmodSync(filePath, 0o755);
    assert.equal(isExecutableFile(filePath), true);
    assert.equal(isExecutableFile(scratchDir), false);
  });

  it('matches control and bidi characters via CONTROL_OR_BIDI_RE', () => {
    assert.equal(CONTROL_OR_BIDI_RE.test('normal-text_123'), false);
    assert.equal(CONTROL_OR_BIDI_RE.test('bad\u2028sep'), true);
    assert.equal(CONTROL_OR_BIDI_RE.test('bad\u202ebidi'), true);
    assert.equal(CONTROL_OR_BIDI_RE.test('bad\x00null'), true);
  });

  it('suppresses ESRCH on fallback child.kill() with zero stderr noise and guards pid <= 0', () => {
    // Regression counterexample for .pi/extensions/owo-subagent.ts:1044 inverted typeof check.
    const logged = [];
    const origKill = process.kill;
    const origStderrWrite = process.stderr.write.bind(process.stderr);
    let stderrOut = '';
    process.stderr.write = (chunk) => {
      stderrOut += String(chunk);
      return true;
    };

    const killCalls = [];
    process.kill = (pid, sig) => {
      killCalls.push([pid, sig]);
      throw Object.assign(new Error('kill EPERM'), { code: 'EPERM' });
    };

    try {
      let fallbackCalls = 0;
      const exitedChild = {
        pid: 424242,
        exitCode: null,
        signalCode: null,
        kill(sig) {
          fallbackCalls += 1;
          throw Object.assign(new Error(`kill ${sig} ESRCH`), { code: 'ESRCH' });
        },
      };

      terminateProcessGroup(exitedChild, 'SIGTERM', {
        processGroup: true,
        logErr: (ctx, err) => logged.push([ctx, err]),
      });

      assert.deepEqual(killCalls, [[-424242, 'SIGTERM']]);
      assert.equal(fallbackCalls, 1);
      assert.deepEqual(logged, [], 'ESRCH on fallback child.kill() must not invoke logErr');
      assert.equal(stderrOut, '', 'ESRCH on fallback child.kill() must produce zero stderr noise');

      // Non-ESRCH fallback error IS logged.
      const permChild = {
        pid: 424243,
        exitCode: null,
        signalCode: null,
        kill() {
          throw Object.assign(new Error('kill EPERM'), { code: 'EPERM' });
        },
      };
      terminateProcessGroup(permChild, 'SIGKILL', {
        processGroup: true,
        logErr: (ctx, err) => logged.push([ctx, err]),
      });
      assert.equal(logged.length, 1);

      // Guard pid <= 0 or non-number: never signals process group 0!
      killCalls.length = 0;
      for (const badPid of [undefined, null, 0, -1, NaN]) {
        terminateProcessGroup({ pid: badPid, exitCode: null, signalCode: null, kill() { throw new Error('must not kill'); } });
      }
      assert.deepEqual(killCalls, []);
    } finally {
      process.kill = origKill;
      process.stderr.write = origStderrWrite;
    }
  });

  it('destroys child streams safely when optional streams are absent', () => {
    const destroyed = [];
    destroyChildStreams({
      stdin: { destroy: () => destroyed.push('stdin') },
      stdout: undefined,
      stderr: { destroy: () => destroyed.push('stderr') },
    });
    assert.deepEqual(destroyed, ['stdin', 'stderr']);
  });

  it('runs bounded commands with stdin, output capping, and timeout process-group kill', async () => {
    const okRes = await runBoundedCommand(
      process.execPath,
      ['-e', 'let d="";process.stdin.on("data",c=>d+=c);process.stdin.on("end",()=>process.stdout.write("echo:"+d))'],
      { stdin: 'hello', timeoutMs: 5000 },
    );
    assert.equal(okRes.code, 0);
    assert.equal(okRes.timedOut, false);
    assert.equal(okRes.stdout, 'echo:hello');

    const cappedRes = await runBoundedCommand(
      process.execPath,
      ['-e', 'process.stdout.write("a".repeat(500)); process.stderr.write("b".repeat(500));'],
      { timeoutMs: 5000, maxOutputBytes: 64, combineStreams: true },
    );
    assert.equal(cappedRes.code, 0);
    assert.equal(Buffer.byteLength(cappedRes.stdout, 'utf8'), 64);
    assert.equal(Buffer.byteLength(cappedRes.stderr, 'utf8'), 64);
    assert.equal(Buffer.byteLength(cappedRes.combined, 'utf8'), 64);

    const pidFile = path.join(scratchDir, 'timeout-child.pid');
    const timeoutRes = await runBoundedCommand(
      '/bin/sh',
      ['-c', 'printf "%s" "$$" > "$1"; sleep 10', '_', pidFile],
      { timeoutMs: 300 },
    );
    assert.equal(timeoutRes.timedOut, true);
    assert.equal(timeoutRes.errorKind, 'timeout');
    const pid = Number(fs.readFileSync(pidFile, 'utf8').trim());
    assert.ok(Number.isSafeInteger(pid) && pid > 0);
    assert.throws(() => process.kill(pid, 0), /ESRCH/);
  });
});
