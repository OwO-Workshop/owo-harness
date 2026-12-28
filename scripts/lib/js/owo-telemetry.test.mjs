import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { after, describe, it } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

const currentDir = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(currentDir, '../../..');
const telemetryExtPath = path.join(repoRoot, '.pi', 'extensions', 'owo-telemetry.ts');

const scratchRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'owo-telemetry-'));
after(() => {
  fs.rmSync(scratchRoot, { recursive: true, force: true });
});

function copyJsLib(destRoot) {
  const destLib = path.join(destRoot, 'scripts', 'lib', 'js');
  fs.mkdirSync(destLib, { recursive: true });
  for (const entry of fs.readdirSync(currentDir)) {
    if (entry.endsWith('.mjs') && !entry.endsWith('.test.mjs')) {
      fs.copyFileSync(path.join(currentDir, entry), path.join(destLib, entry));
    }
  }
}

describe('Pi extension owo-telemetry.ts', () => {
  it('sets badge, registers /owo-doctor and /owo-sync, bridges telemetry without OSC or usage.txt clobber', async () => {
    const mod = await import(pathToFileURL(telemetryExtPath).href);
    assert.equal(typeof mod.default, 'function');

    const telHome = path.join(scratchRoot, 'pi-tel-home');
    const telOwo = path.join(telHome, '.owo');
    const telBin = path.join(scratchRoot, 'pi-tel-bin');
    const telLog = path.join(scratchRoot, 'pi-tel-owo.jsonl');
    const usageFile = path.join(telOwo, 'cache', 'usage.txt');
    const usageSentinel = '1700000000\t12.0\t2h\t25.0\t3d\t4\n';

    fs.mkdirSync(path.join(telOwo, 'cache'), { recursive: true });
    fs.mkdirSync(telBin, { recursive: true });
    fs.writeFileSync(usageFile, usageSentinel);

    const sq = (s) => `'${s.replace(/'/g, "'\\''")}'`;
    fs.writeFileSync(
      path.join(telBin, 'owo'),
      `#!/bin/bash
python3 -c 'import json, sys; print(json.dumps(sys.argv[1:]))' "$@" >> ${sq(telLog)}
`,
      { mode: 0o755 },
    );

    const waitForLines = async (filePath, expectedCount, timeoutMs = 4000) => {
      const deadline = Date.now() + timeoutMs;
      while (Date.now() < deadline) {
        if (fs.existsSync(filePath)) {
          const lines = fs
            .readFileSync(filePath, 'utf8')
            .split('\n')
            .filter((line) => line.trim().length > 0);
          if (lines.length >= expectedCount) {
            return lines.map((line) => JSON.parse(line));
          }
        }
        await new Promise((resolve) => setTimeout(resolve, 25));
      }
      const actual = fs.existsSync(filePath) ? fs.readFileSync(filePath, 'utf8') : '<missing>';
      throw new Error(`timed out waiting for ${expectedCount} log lines in ${filePath}; got:\n${actual}`);
    };

    const prevEnv = {
      HOME: process.env.HOME,
      OWO_HOME: process.env.OWO_HOME,
      OWO_BIN: process.env.OWO_BIN,
      OWO_SESSION_ID: process.env.OWO_SESSION_ID,
      OWO_PI_SUBAGENT: process.env.OWO_PI_SUBAGENT,
      PATH: process.env.PATH,
    };
    process.env.HOME = telHome;
    process.env.OWO_HOME = telOwo;
    delete process.env.OWO_BIN;
    delete process.env.OWO_SESSION_ID;
    delete process.env.OWO_PI_SUBAGENT;
    process.env.PATH = `${telBin}:${prevEnv.PATH || ''}`;

    let stdoutCaptured = '';
    const origStdoutWrite = process.stdout.write.bind(process.stdout);
    process.stdout.write = (chunk, ...rest) => {
      stdoutCaptured += String(chunk);
      return origStdoutWrite(chunk, ...rest);
    };

    try {
      const handlers = Object.create(null);
      const commands = Object.create(null);
      mod.default({
        on(eventName, fn) { handlers[eventName] = fn; },
        registerCommand(name, opts) { commands[name] = opts; },
      });

      assert.equal(typeof handlers.session_start, 'function');
      assert.equal(typeof handlers.turn_start, 'function');
      assert.equal(typeof handlers.turn_end, 'function');
      assert.equal(typeof handlers.session_shutdown, 'function');
      assert.equal(typeof commands['owo-doctor']?.handler, 'function');
      assert.equal(typeof commands['owo-sync']?.handler, 'function');

      const statuses = [];
      const ctxOutside = {
        model: { provider: 'anthropic', id: 'claude-sonnet-4-5', contextWindow: 200000 },
        sessionManager: { getSessionId: () => 'pi-sess-outside' },
        getContextUsage: () => ({ tokens: 20000, contextWindow: 200000, percent: 10 }),
        ui: { setStatus: (key, text) => statuses.push([key, text]), notify: () => {} },
      };
      await handlers.session_start({}, ctxOutside);
      await handlers.turn_start({}, ctxOutside);
      await handlers.turn_end(
        { message: { role: 'assistant', usage: { input: 1000, output: 200, cacheRead: 300, cacheWrite: 50, cost: { total: 0.01 } } } },
        ctxOutside,
      );
      await handlers.session_shutdown({}, ctxOutside);
      await new Promise((resolve) => setTimeout(resolve, 100));

      assert.deepEqual(statuses, [['owo', 'owo-guard']]);
      assert.equal(fs.existsSync(telLog), false);

      process.env.OWO_SESSION_ID = 'sess-pi-186';
      const statusesIn = [];
      let ctxUsage = { tokens: 40000, contextWindow: 200000, percent: 20 };
      const ctxInside = {
        model: { provider: 'anthropic', id: 'claude-opus-4-6', contextWindow: 200000 },
        sessionManager: { getSessionId: () => 'pi-resume-186' },
        getContextUsage: () => ctxUsage,
        ui: { setStatus: (key, text) => statusesIn.push([key, text]), notify: () => {} },
      };

      await handlers.session_start({}, ctxInside);
      const afterStart = await waitForLines(telLog, 1);
      assert.deepEqual(afterStart[0].slice(0, 3), ['ptyd', 'session_telemetry', '--json']);
      const startPayload = JSON.parse(afterStart[0][3]);
      assert.equal(startPayload.session_id, 'sess-pi-186');
      assert.equal(startPayload.agent, 'pi');
      assert.equal(startPayload.provider, 'anthropic');
      assert.equal(startPayload.model, 'claude-opus-4-6');
      assert.equal(startPayload.ctx_pct, 20);
      assert.equal(startPayload.resume_id, 'pi-resume-186');
      assert.deepEqual(statusesIn, [['owo', 'owo-guard']]);

      const turn1Msg = {
        role: 'assistant',
        timestamp: 1700000100000,
        usage: { input: 1200, output: 300, cacheRead: 800, cacheWrite: 200, cost: { total: 0.0042 } },
      };
      ctxUsage = { tokens: 50000, contextWindow: 200000, percent: 25 };
      if (typeof handlers.message_end === 'function') {
        await handlers.message_end({ message: turn1Msg }, ctxInside);
      }
      await handlers.turn_end({ message: turn1Msg }, ctxInside);

      const afterTurn1 = await waitForLines(telLog, 2);
      const turn1Payload = JSON.parse(afterTurn1[afterTurn1.length - 1][3]);
      assert.equal(turn1Payload.ctx_pct, 25);
      assert.equal(turn1Payload.tokens.input, 1200);
      assert.equal(turn1Payload.tokens.output, 300);
      assert.equal(turn1Payload.tokens.cache_read, 800);
      assert.equal(turn1Payload.tokens.cache_write, 200);
      assert.equal(turn1Payload.tokens.context_used, 50000);
      assert.equal(turn1Payload.tokens.context_window, 200000);
      assert.equal(turn1Payload.cost_usd, 0.0042);

      const countBeforeShutdown = fs.readFileSync(telLog, 'utf8').split('\n').filter((l) => l.trim()).length;
      await handlers.session_shutdown({}, ctxInside);
      const afterShutdown = await waitForLines(telLog, countBeforeShutdown + 1);
      assert.deepEqual(JSON.parse(afterShutdown[afterShutdown.length - 1][3]), { session_id: 'sess-pi-186', clear: true });

      const countBeforeSub = afterShutdown.length;
      process.env.OWO_PI_SUBAGENT = '1';
      const subStatuses = [];
      await handlers.session_start({}, { ...ctxInside, ui: { setStatus: (k, v) => subStatuses.push([k, v]) } });
      await handlers.turn_start({}, ctxInside);
      await handlers.turn_end({ message: turn1Msg }, ctxInside);
      await handlers.session_shutdown({}, ctxInside);
      await new Promise((resolve) => setTimeout(resolve, 100));
      const countAfterSub = fs.readFileSync(telLog, 'utf8').split('\n').filter((l) => l.trim()).length;
      assert.equal(countAfterSub, countBeforeSub);
      assert.deepEqual(subStatuses, []);
      delete process.env.OWO_PI_SUBAGENT;

      const invalidCtx = {
        model: { provider: 'bad\u2028prov', id: 'claude-opus-4-6', contextWindow: 100000 },
        sessionManager: { getSessionId: () => 'bad:colon/token' },
        getContextUsage: () => undefined,
        ui: { setStatus: () => {}, notify: () => {} },
      };
      await handlers.session_start({}, invalidCtx);
      await handlers.turn_end(
        { message: { role: 'assistant', timestamp: 1700000200000, usage: { input: 1e25, output: 10000, totalTokens: 25000 } } },
        invalidCtx,
      );
      const afterFallback = await waitForLines(telLog, countAfterSub + 2);
      const fallbackPayload = JSON.parse(afterFallback[afterFallback.length - 1][3]);
      assert.equal(fallbackPayload.provider, undefined);
      assert.equal(fallbackPayload.resume_id, undefined);
      assert.equal(fallbackPayload.tokens.input, 0);
      assert.equal(fallbackPayload.tokens.context_used, 25000);
      assert.equal(fallbackPayload.ctx_pct, 25);

      const postCompactCtx = {
        model: { provider: 'anthropic', id: 'claude-opus-4-6', contextWindow: 100000 },
        sessionManager: { getSessionId: () => 'valid-resume-2' },
        getContextUsage: () => ({ tokens: null, contextWindow: 100000, percent: null }),
        ui: { setStatus: () => {}, notify: () => {} },
      };
      await handlers.turn_start({}, postCompactCtx);
      const afterCompact = await waitForLines(telLog, afterFallback.length + 1);
      const compactPayload = JSON.parse(afterCompact[afterCompact.length - 1][3]);
      assert.equal(compactPayload.ctx_pct, undefined);
      assert.equal(compactPayload.resume_id, 'valid-resume-2');
      await handlers.session_shutdown({}, postCompactCtx);

      process.env.OWO_BIN = '';
      await handlers.session_start({}, ctxInside);
      await handlers.turn_start({}, ctxInside);
      await handlers.session_shutdown({}, ctxInside);
      process.env.PATH = '/nonexistent';
      delete process.env.OWO_BIN;
      await handlers.session_start({}, ctxInside);
      await handlers.turn_end({ message: { role: 'assistant', usage: { input: 10, output: 5 } } }, ctxInside);
      await handlers.session_shutdown({}, ctxInside);
      await new Promise((resolve) => setTimeout(resolve, 100));

      process.env.PATH = `${telBin}:${prevEnv.PATH || ''}`;
      const cmdFixtureDir = path.join(scratchRoot, 'pi-tel-cmd-fixture');
      const cmdLog = path.join(scratchRoot, 'pi-tel-sync-cmd.log');
      fs.mkdirSync(path.join(cmdFixtureDir, '.pi', 'extensions'), { recursive: true });
      fs.mkdirSync(path.join(cmdFixtureDir, 'libexec'), { recursive: true });
      fs.writeFileSync(path.join(cmdFixtureDir, 'package.json'), '{"type":"module"}\n');
      fs.copyFileSync(telemetryExtPath, path.join(cmdFixtureDir, '.pi', 'extensions', 'owo-telemetry.ts'));
      copyJsLib(cmdFixtureDir);
      fs.writeFileSync(
        path.join(cmdFixtureDir, 'libexec', 'owo-sync'),
        `#!/bin/bash
printf '%s\\n' "$*" >> ${sq(cmdLog)}
echo "owo-sync ok: $*"
`,
        { mode: 0o755 },
      );
      const cmdMod = await import(
        pathToFileURL(path.join(cmdFixtureDir, '.pi', 'extensions', 'owo-telemetry.ts')).href,
      );
      const regCmds = Object.create(null);
      cmdMod.default({
        on: () => {},
        registerCommand: (name, opts) => { regCmds[name] = opts; },
      });
      const notices = [];
      const cmdCtx = { ui: { notify: (msg, level) => notices.push({ msg, level }) } };
      await regCmds['owo-doctor'].handler('', cmdCtx);
      await regCmds['owo-sync'].handler('--dry-run --offline', cmdCtx);
      await regCmds['owo-sync'].handler('--bad-flag', cmdCtx);

      const syncCalls = fs.readFileSync(cmdLog, 'utf8').trim().split('\n');
      assert.deepEqual(syncCalls, ['--doctor', '--dry-run --offline']);
      assert.equal(notices[0].level, 'info');
      assert.equal(notices[1].level, 'info');
      assert.equal(notices[2].level, 'warning');

      assert.equal(fs.readFileSync(usageFile, 'utf8'), usageSentinel);
      assert.ok(!stdoutCaptured.includes('\x1b]'));
    } finally {
      process.stdout.write = origStdoutWrite;
      for (const [key, val] of Object.entries(prevEnv)) {
        if (val === undefined) delete process.env[key];
        else process.env[key] = val;
      }
    }
  });
});
