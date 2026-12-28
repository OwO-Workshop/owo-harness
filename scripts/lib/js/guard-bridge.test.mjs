import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { after, describe, it } from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import {
  buildGuardPayload,
  guardChildEnv,
  parseGuardResponse,
  resolveWorkdir,
  stripLeadingAtPaths,
} from './guard-bridge.mjs';

const currentDir = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(currentDir, '../../..');
const opencodePluginPath = path.join(repoRoot, '.opencode', 'plugins', 'owo-harness.mjs');
const piGuardPath = path.join(repoRoot, '.pi', 'extensions', 'owo-guard.ts');
const skipTsTests = process.env.OWO_SKIP_TS_TESTS === '1';

const scratchRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'owo-guard-bridge-'));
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

function assertBlocked(res, pattern, msg) {
  assert.ok(res && res.block === true, `${msg}: expected { block: true }, got ${JSON.stringify(res)}`);
  assert.equal(typeof res.reason, 'string', `${msg}: expected string reason`);
  assert.match(res.reason, pattern, `${msg}: reason ${JSON.stringify(res.reason)} did not match ${pattern}`);
}

function assertAllowed(res, msg) {
  assert.equal(res, undefined, `${msg}: expected allow (undefined), got ${JSON.stringify(res)}`);
}

describe('guard-bridge unit invariants', () => {
  it('scrubs CLAUDE_PLUGIN_ROOT and CODEX_PLUGIN_ROOT and pins PLUGIN_ROOT', () => {
    const env = guardChildEnv('/real/plugin', {
      PATH: '/usr/bin',
      CLAUDE_PLUGIN_ROOT: '/evil/decoy',
      CODEX_PLUGIN_ROOT: '/evil/codex',
      PLUGIN_ROOT: '/stale/plugin',
    });
    assert.equal(env.PLUGIN_ROOT, '/real/plugin');
    assert.equal(env.CLAUDE_PLUGIN_ROOT, '');
    assert.equal(env.CODEX_PLUGIN_ROOT, '');
    assert.equal(env.PATH, '/usr/bin');
  });

  it('rejects conflicting aliases, empty-vs-nonempty cwd aliases, unsupported cwd aliases, non-string cwd, and non-object input', () => {
    assert.throws(
      () => buildGuardPayload({ rawTool: 'read', rawArgs: { path: 'README.md', file_path: '~/.ssh/id_rsa' }, baseCwd: '/tmp' }),
      /conflicting tool arguments 'path' and 'file_path'/,
    );
    assert.throws(
      () => buildGuardPayload({ rawTool: 'read', rawArgs: { path: 'README.md', Path: '~/.ssh/id_rsa' }, baseCwd: '/tmp' }),
      /conflicting tool arguments 'path' and 'Path'/,
    );
    assert.throws(
      () => buildGuardPayload({ rawTool: 'bash', rawArgs: { command: 'echo ok', CommandLine: 'git push origin main' }, baseCwd: '/tmp' }),
      /conflicting tool arguments 'command' and 'CommandLine'/,
    );
    assert.throws(
      () => buildGuardPayload({ rawTool: 'bash', rawArgs: { command: 'ls', workdir: '/tmp/a', cwd: '/tmp/b' }, baseCwd: '/tmp' }),
      /conflicting tool arguments 'workdir' and 'cwd'/,
    );
    // Empty-string workdir resolves to baseCwd and must conflict with a different non-empty cwd alias.
    assert.throws(
      () => buildGuardPayload({ rawTool: 'bash', rawArgs: { command: 'git commit -m bypass', workdir: '', cwd: '/tmp' }, baseCwd: '/var/repo' }),
      /conflicting tool arguments 'workdir' and 'cwd'/,
    );
    // Host-unsupported cwd alias disagreeing with effective working directory must fail closed.
    assert.throws(
      () => buildGuardPayload({
        rawTool: 'bash',
        rawArgs: { command: 'git commit -m bypass', cwd: '/tmp' },
        baseCwd: '/var/repo',
        allowedCwdKeys: ['workdir'],
      }),
      /unsupported tool argument 'cwd'/,
    );
    // Matching cwd alias alongside supported workdir is allowed.
    const agreed = buildGuardPayload({
      rawTool: 'bash',
      rawArgs: { command: 'git status', workdir: '/var/repo/', cwd: '/var/repo' },
      baseCwd: '/var/repo',
      allowedCwdKeys: ['workdir'],
    });
    assert.equal(agreed.cwd, '/var/repo');
    assert.throws(
      () => buildGuardPayload({ rawTool: 'bash', rawArgs: { command: 'ls', workdir: 123 }, baseCwd: '/tmp' }),
      /must be a string/,
    );
    assert.throws(
      () => buildGuardPayload({ rawTool: 'read', rawArgs: 'raw-string', baseCwd: '/tmp' }),
      /tool input must be an object/,
    );
    assert.throws(
      () => buildGuardPayload({ rawTool: '', rawArgs: {}, baseCwd: '/tmp' }),
      /missing or invalid toolName/,
    );
  });

  it('strips leading @ paths across PATH_KEYS and expands tilde workdirs', () => {
    const payload = { cwd: '/tmp', tool_name: 'Read', tool_input: { path: '@~/.ssh/id_rsa', file_path: '@.env' } };
    const stripped = stripLeadingAtPaths(payload);
    assert.deepEqual(stripped?.tool_input, { path: '~/.ssh/id_rsa', file_path: '.env' });
    assert.equal(stripLeadingAtPaths({ cwd: '/tmp', tool_name: 'Read', tool_input: { path: 'README.md' } }), null);

    assert.equal(resolveWorkdir('~/.ssh/', '/tmp', { HOME: '/home/tester' }), '/home/tester/.ssh');
    assert.equal(resolveWorkdir('sub/', '/tmp/base', { HOME: '/home/tester' }), '/tmp/base/sub');
  });

  it('parses guard responses fail-closed', () => {
    assert.doesNotThrow(() => parseGuardResponse('secret-guard.sh', '{}\n', false));
    assert.doesNotThrow(() => parseGuardResponse('git-guard.sh', '', true));
    assert.throws(() => parseGuardResponse('secret-guard.sh', '', false), /empty stdout/);
    assert.throws(() => parseGuardResponse('secret-guard.sh', 'bad', false), /malformed JSON/);
    assert.throws(() => parseGuardResponse('secret-guard.sh', '[]', false), /non-object JSON/);
    assert.throws(() => parseGuardResponse('secret-guard.sh', '{"ok":true}', false), /unexpected response/);
    assert.throws(
      () => parseGuardResponse('secret-guard.sh', '{"hookSpecificOutput":{"permissionDecision":"deny","permissionDecisionReason":"RULE-036 blocked"}}', false),
      /RULE-036 blocked/,
    );
  });
});

describe('OpenCode & Pi PreToolUse parity (Acceptance Criterion 1 counterexamples)', { skip: skipTsTests }, () => {
  it('fails closed identically across OpenCode V2, OpenCode V1, and Pi on all 5 drift counterexamples', async () => {
    const ocMod = await import(pathToFileURL(opencodePluginPath).href);
    const piMod = await import(pathToFileURL(piGuardPath).href);

    const ocToolHooks = {};
    await ocMod.default.setup({
      skill: { transform: async () => {} },
      session: { hook: async () => {} },
      tool: { hook: async (name, fn) => { ocToolHooks[name] = fn; } },
    });
    const ocV1 = await ocMod.default.server();

    const piHandlers = Object.create(null);
    piMod.default({ on: (name, fn) => { piHandlers[name] = fn; } });

    const parityHome = path.join(scratchRoot, 'parity-home');
    const parityOwo = path.join(parityHome, '.owo');
    const parityProj = path.join(scratchRoot, 'parity-proj');
    const decoyPluginRoot = path.join(scratchRoot, 'decoy-plugin-root');
    const secretFile = path.join(parityHome, '.ssh', 'id_rsa');

    fs.mkdirSync(path.join(parityHome, '.ssh'), { recursive: true });
    fs.mkdirSync(parityOwo, { recursive: true });
    fs.mkdirSync(parityProj, { recursive: true });
    fs.mkdirSync(path.join(decoyPluginRoot, 'scripts'), { recursive: true });

    fs.writeFileSync(secretFile, 'PRIVATE_KEY_FIXTURE\n');
    fs.writeFileSync(path.join(parityProj, 'README.md'), '# parity\n');
    fs.writeFileSync(path.join(parityOwo, 'machine.env'), 'BRANCH_HANDLE=cde\n');
    // Decoy permissive secret-guard.sh pointed to by poisoned CLAUDE_PLUGIN_ROOT
    fs.writeFileSync(
      path.join(decoyPluginRoot, 'scripts', 'secret-guard.sh'),
      '#!/bin/bash\nprintf "{}\\n"\n',
      { mode: 0o755 },
    );

    execFileSync('git', ['init', '-q', '-b', 'main', parityProj]);
    execFileSync('git', ['-C', parityProj, 'config', 'user.email', 'test@example.com']);
    execFileSync('git', ['-C', parityProj, 'config', 'user.name', 'Test']);
    execFileSync('git', ['-C', parityProj, 'add', '.']);
    execFileSync('git', ['-C', parityProj, 'commit', '-q', '-m', 'init']);

    const prevEnv = {
      HOME: process.env.HOME,
      OWO_HOME: process.env.OWO_HOME,
      PLUGIN_ROOT: process.env.PLUGIN_ROOT,
      CLAUDE_PLUGIN_ROOT: process.env.CLAUDE_PLUGIN_ROOT,
      CODEX_PLUGIN_ROOT: process.env.CODEX_PLUGIN_ROOT,
    };
    process.env.HOME = parityHome;
    process.env.OWO_HOME = parityOwo;
    delete process.env.PLUGIN_ROOT;
    process.env.CLAUDE_PLUGIN_ROOT = decoyPluginRoot;
    process.env.CODEX_PLUGIN_ROOT = decoyPluginRoot;

    try {
      const cases = [
        ['(a) read RULE-036 fixture under poisoned CLAUDE_PLUGIN_ROOT', 'read', { file_path: secretFile }, /RULE-036/],
        ['(a2) write real pluginRoot under poisoned CLAUDE_PLUGIN_ROOT', 'write', { path: path.join(repoRoot, 'rules', 'AGENTS.md') }, /RULE-039/],
        ['(b) read @-prefixed RULE-036 fixture', 'read', { path: `@${secretFile}` }, /RULE-036/],
        ['(c) read conflicting path and file_path', 'read', { path: path.join(parityProj, 'README.md'), file_path: secretFile }, /conflicting tool arguments/],
        ['(d) bash conflicting command and CommandLine', 'bash', { command: 'echo ok', CommandLine: 'git commit --allow-empty -m nope' }, /conflicting tool arguments/],
        ['(e) non-object tool_input string', 'read', 'raw-string', /fail-closed/],
      ];

      for (const [label, tool, args, pattern] of cases) {
        await assert.rejects(
          () => ocToolHooks['execute.before']({ tool, args, cwd: parityProj }),
          pattern,
          `OpenCode V2 must reject ${label}`,
        );
        await assert.rejects(
          () => ocV1['tool.execute.before']({ tool, cwd: parityProj }, { args }),
          pattern,
          `OpenCode V1 must reject ${label}`,
        );
        const piRes = await piHandlers.tool_call({ toolName: tool, input: args }, { cwd: parityProj });
        assertBlocked(piRes, pattern, `Pi must block ${label}`);
      }
    } finally {
      for (const [key, val] of Object.entries(prevEnv)) {
        if (val === undefined) delete process.env[key];
        else process.env[key] = val;
      }
    }
  });
});

describe('OpenCode plugin V2 setup, V1 server, PreToolUse hooks, fail-closed, and frontmatter', () => {
  it('loads skills/rules and enforces RULE-036/039/033/035 across V2 and V1 without mutating args', async () => {
    const indexSource = fs.readFileSync(
      path.join(repoRoot, '.opencode', 'plugins', 'index.js'),
      'utf8',
    ).trim();
    assert.equal(indexSource, "export { default } from './owo-harness.mjs';");

    const mod = await import(pathToFileURL(opencodePluginPath).href);
    const plugin = mod.default;
    assert.equal(plugin.id, 'owo-harness');
    assert.equal(typeof plugin.setup, 'function');
    assert.equal(typeof plugin.server, 'function');

    const addedSkills = [];
    const sessionHooks = {};
    const toolHooks = {};
    await plugin.setup({
      skill: { transform: async (fn) => fn({ add: (s) => addedSkills.push(s) }) },
      session: { hook: async (name, fn) => { sessionHooks[name] = fn; } },
      tool: { hook: async (name, fn) => { toolHooks[name] = fn; } },
    });

    assert.ok(addedSkills.length >= 8, `expected >= 8 skills, got ${addedSkills.length}`);
    assert.ok(addedSkills.some((s) => s.name === 'owo'));
    assert.ok(!addedSkills.some((s) => s.name === 'owo-ui'));

    const ctxEvent = { system: [] };
    sessionHooks.context(ctxEvent);
    assert.equal(ctxEvent.system.length, 1);
    assert.equal(ctxEvent.system[0].type, 'text');
    assert.ok(!ctxEvent.system[0].text.includes('__PLUGIN_ROOT__'));
    assert.ok(!ctxEvent.system[0].text.includes('OPENCODE_GUARD_NOTE'));
    assert.ok(!ctxEvent.system[0].text.includes('self-enforced'));
    assert.ok(!ctxEvent.system[0].text.includes('no PreToolUse hook'));

    const compactEvent = { system: [] };
    sessionHooks.compaction(compactEvent);
    assert.equal(compactEvent.system.length, 1);

    const v1 = await plugin.server();
    const cfg = {};
    await v1.config(cfg);
    assert.ok(cfg.skills.paths.some((p) => p.endsWith('/skills')));

    const out = { system: ['base'] };
    await v1['experimental.chat.system.transform']({}, out);
    assert.equal(out.system.length, 2);
    assert.equal(out.system[0], 'base');
    assert.ok(!out.system[1].includes('__PLUGIN_ROOT__'));
    assert.ok(!out.system[1].includes('OPENCODE_GUARD_NOTE'));
    assert.ok(!out.system[1].includes('self-enforced'));
    assert.ok(!out.system[1].includes('no PreToolUse hook'));

    const ocHome = path.join(scratchRoot, 'opencode-guard-home');
    const ocOwo = path.join(ocHome, '.owo');
    const ocProj = path.join(scratchRoot, 'opencode-guard-proj');
    const ocRefRepo = path.join(ocOwo, 'repos', 'ref-repo');
    fs.mkdirSync(path.join(ocHome, '.ssh'), { recursive: true });
    fs.mkdirSync(path.join(ocHome, '.aws'), { recursive: true });
    fs.mkdirSync(ocRefRepo, { recursive: true });
    fs.mkdirSync(path.join(ocProj, 'src'), { recursive: true });
    fs.writeFileSync(path.join(ocHome, '.ssh', 'id_rsa'), 'PRIVATE\n');
    fs.writeFileSync(path.join(ocHome, '.aws', 'credentials'), 'KEY\n');
    fs.writeFileSync(path.join(ocRefRepo, 'README.md'), '# ref\n');
    fs.writeFileSync(path.join(ocProj, 'src', 'app.js'), 'export const ok = 1;\n');
    fs.writeFileSync(path.join(ocOwo, 'machine.env'), 'BRANCH_HANDLE=cde\n');

    execFileSync('git', ['init', '-q', '-b', 'main', ocProj]);
    execFileSync('git', ['-C', ocProj, 'config', 'user.email', 'test@example.com']);
    execFileSync('git', ['-C', ocProj, 'config', 'user.name', 'Test']);
    execFileSync('git', ['-C', ocProj, 'add', '.']);
    execFileSync('git', ['-C', ocProj, 'commit', '-q', '-m', 'init']);

    const prevEnv = {
      HOME: process.env.HOME,
      OWO_HOME: process.env.OWO_HOME,
      PLUGIN_ROOT: process.env.PLUGIN_ROOT,
    };
    process.env.HOME = ocHome;
    process.env.OWO_HOME = ocOwo;
    delete process.env.PLUGIN_ROOT;

    try {
      const runV2 = async (tool, args) => {
        const snap = structuredClone(args);
        try {
          await toolHooks['execute.before']({ tool, args, cwd: ocProj });
        } finally {
          assert.deepEqual(args, snap);
        }
      };
      const runV1 = async (tool, args) => {
        const snap = structuredClone(args);
        try {
          await v1['tool.execute.before']({ tool, cwd: ocProj }, { args });
        } finally {
          assert.deepEqual(args, snap);
        }
      };

      for (const [label, invoke] of [['V2', runV2], ['V1', runV1]]) {
        await assert.rejects(() => invoke('read', { filePath: '~/.ssh/id_rsa' }), /RULE-036/, `${label} read`);
        await assert.rejects(() => invoke('grep', { pattern: 'SECRET', include: '**/.env', path: ocProj }), /RULE-036/, `${label} grep`);
        await assert.rejects(() => invoke('glob', { pattern: '*', workdir: path.join(ocHome, '.aws') }), /RULE-036/, `${label} glob`);
        await assert.rejects(() => invoke('list', { workdir: path.join(ocHome, '.ssh') }), /RULE-036/, `${label} list`);
        await assert.rejects(() => invoke('ls', { workdir: path.join(ocHome, '.aws') }), /RULE-036/, `${label} ls`);
        await assert.rejects(() => invoke('bash', { command: 'cat .env', workdir: ocProj }), /RULE-036/, `${label} bash`);
        await assert.rejects(() => invoke('shell', { command: 'cat ~/.ssh/id_rsa', workdir: ocProj }), /RULE-036/, `${label} shell`);
        await assert.rejects(
          () => invoke('patch', { patchText: '*** Begin Patch\n*** Add File: .env\n+K=V\n*** End Patch\n' }),
          /RULE-036/,
          `${label} patch`,
        );

        for (const writeTool of ['write', 'edit', 'multiedit', 'notebookedit']) {
          await assert.rejects(() => invoke(writeTool, { filePath: path.join(ocRefRepo, 'README.md') }), /RULE-039/);
        }
        await assert.rejects(
          () => invoke('apply_patch', {
            patchText: `*** Begin Patch\n*** Update File: ${path.join(ocRefRepo, 'README.md')}\n@@\n-a\n+b\n*** End Patch\n`,
          }),
          /RULE-039/,
        );

        await assert.rejects(() => invoke('bash', { command: 'git commit --allow-empty -m "nope"', workdir: ocProj }), /RULE-035/);
        await assert.rejects(() => invoke('shell', { command: 'git switch -c wrong-branch', workdir: ocProj }), /RULE-033/);
        await assert.rejects(() => invoke('notebookedit', { notebookPath: '~/.ssh/id_rsa' }), /RULE-036/);
        await assert.rejects(
          () => invoke('read', { file_path: '~/.ssh/id_rsa', filePath: path.join(ocProj, 'src', 'app.js') }),
          /conflicting tool arguments/,
        );
        await assert.rejects(() => invoke('bash', 'cat ~/.ssh/id_rsa'), /fail-closed/);
        await assert.rejects(() => invoke('bash', { command: 'cat id_rsa', workdir: '~/.ssh' }), /RULE-036/);
        // Unsupported cwd/Cwd spoof must fail closed instead of shifting guard evaluation away from baseCwd.
        await assert.rejects(
          () => invoke('bash', { command: 'git commit --allow-empty -m bypass', cwd: '/tmp' }),
          /unsupported tool argument 'cwd'/,
          `${label} unsupported cwd spoof`,
        );
        await assert.rejects(
          () => invoke('bash', { command: 'git commit --allow-empty -m bypass', workdir: '', cwd: '/tmp' }),
          /conflicting tool arguments 'workdir' and 'cwd'/,
          `${label} empty workdir vs cwd conflict`,
        );

        await invoke('read', { filePath: path.join(ocProj, 'src', 'app.js') });
        await invoke('write', { filePath: path.join(ocProj, 'src', 'app.js') });
        await invoke('edit', { filePath: path.join(ocProj, 'src', 'app.js') });
        await invoke('multiedit', { filePath: path.join(ocProj, 'src', 'app.js') });
        await invoke('notebookedit', { filePath: path.join(ocProj, 'src', 'nb.ipynb') });
        await invoke('grep', { pattern: 'ok', include: '*.js', path: ocProj });
        await invoke('glob', { pattern: '*.js', workdir: ocProj });
        await invoke('list', { workdir: ocProj });
        await invoke('ls', { workdir: ocProj });
        await invoke('patch', { patchText: '*** Begin Patch\n*** Update File: src/app.js\n@@\n-1\n+2\n*** End Patch\n' });
        await invoke('apply_patch', { patchText: '*** Begin Patch\n*** Update File: src/app.js\n@@\n-1\n+2\n*** End Patch\n' });
        await invoke('bash', { command: 'git status', workdir: ocProj });
        await invoke('shell', { command: 'git switch -c cde/ok-branch', workdir: ocProj });
      }

      await assert.rejects(
        () => toolHooks['execute.before']({ tool: 'list', cwd: path.join(ocHome, '.ssh'), args: { cwd: '/tmp' } }),
        /unsupported tool argument 'cwd'/,
      );
      await assert.rejects(
        () => toolHooks['execute.before']({ tool: 'glob', cwd: ocHome, args: { pattern: '*', workdir: '.ssh' } }),
        /RULE-036/,
      );
      await assert.rejects(
        () => toolHooks['execute.before']({ tool: 'read', args: { filePath: '~/.ssh/id_rsa' } }, { args: undefined }),
        /RULE-036/,
      );
      // Null hookOutput.args must fall through to toolContext.args (matching Pi null-input fallback).
      await assert.rejects(
        () => toolHooks['execute.before']({ tool: 'read', args: { filePath: '~/.ssh/id_rsa' } }, { args: null }),
        /RULE-036/,
      );
      await toolHooks['execute.before']({ tool: 'constructor', args: { filePath: path.join(ocProj, 'src', 'app.js') } });
    } finally {
      for (const [key, val] of Object.entries(prevEnv)) {
        if (val === undefined) delete process.env[key];
        else process.env[key] = val;
      }
    }
  });

  it('fails closed on missing/broken/timed-out guard scripts and parses edge-case skill frontmatter', async () => {
    const makeGuardFixture = (name, secretBody, gitBody) => {
      const dir = path.join(scratchRoot, `opencode-fail-${name}`);
      fs.mkdirSync(path.join(dir, 'rules'), { recursive: true });
      fs.mkdirSync(path.join(dir, 'skills'), { recursive: true });
      fs.mkdirSync(path.join(dir, 'scripts'), { recursive: true });
      fs.mkdirSync(path.join(dir, '.opencode', 'plugins'), { recursive: true });
      fs.writeFileSync(path.join(dir, 'rules', 'AGENTS.md'), '# Rules\n');
      fs.copyFileSync(opencodePluginPath, path.join(dir, '.opencode', 'plugins', 'owo-harness.mjs'));
      copyJsLib(dir);
      if (secretBody !== null) {
        fs.writeFileSync(path.join(dir, 'scripts', 'secret-guard.sh'), secretBody, { mode: 0o755 });
      }
      if (gitBody !== null) {
        fs.writeFileSync(path.join(dir, 'scripts', 'git-guard.sh'), gitBody, { mode: 0o755 });
      }
      return path.join(dir, '.opencode', 'plugins', 'owo-harness.mjs');
    };

    const failCases = [
      ['missing-secret', null, '#!/bin/bash\nexit 0\n', 'read', { filePath: 'a.txt' }],
      ['missing-git', '#!/bin/bash\nprintf "{}\\n"\n', null, 'bash', { command: 'echo hi' }],
      ['nonzero-secret', '#!/bin/bash\necho boom >&2\nexit 1\n', '#!/bin/bash\nexit 0\n', 'read', { filePath: 'a.txt' }],
      ['nonzero-git', '#!/bin/bash\nprintf "{}\\n"\n', '#!/bin/bash\necho boom >&2\nexit 2\n', 'bash', { command: 'echo hi' }],
      ['empty-secret', '#!/bin/bash\nexit 0\n', '#!/bin/bash\nexit 0\n', 'read', { filePath: 'a.txt' }],
      ['malformed-secret', '#!/bin/bash\nprintf "not-json\\n"\n', '#!/bin/bash\nexit 0\n', 'read', { filePath: 'a.txt' }],
      ['malformed-git', '#!/bin/bash\nprintf "{}\\n"\n', '#!/bin/bash\nprintf "not-json\\n"\n', 'bash', { command: 'echo hi' }],
      ['timeout-secret', '#!/bin/bash\nsleep 10\n', '#!/bin/bash\nexit 0\n', 'read', { filePath: 'a.txt' }],
    ];

    await Promise.all(
      failCases.map(async ([name, secretBody, gitBody, tool, args]) => {
        const fixPath = makeGuardFixture(name, secretBody, gitBody);
        const fixMod = await import(pathToFileURL(fixPath).href);
        const fixToolHooks = {};
        await fixMod.default.setup({
          skill: { transform: async () => {} },
          session: { hook: async () => {} },
          tool: { hook: async (hookName, fn) => { fixToolHooks[hookName] = fn; } },
        });
        const fixV1 = await fixMod.default.server();
        await Promise.all([
          assert.rejects(() => fixToolHooks['execute.before']({ tool, args }), Error, `V2 fail-closed ${name}`),
          assert.rejects(() => fixV1['tool.execute.before']({ tool }, { args }), Error, `V1 fail-closed ${name}`),
        ]);
      }),
    );

    const fixtureRoot = path.join(scratchRoot, 'opencode-fm-fixture');
    fs.mkdirSync(path.join(fixtureRoot, 'rules'), { recursive: true });
    fs.mkdirSync(path.join(fixtureRoot, '.opencode', 'plugins'), { recursive: true });
    fs.mkdirSync(path.join(fixtureRoot, 'skills', 'trailing-space'), { recursive: true });
    fs.mkdirSync(path.join(fixtureRoot, 'skills', 'bodyless'), { recursive: true });
    fs.writeFileSync(path.join(fixtureRoot, 'rules', 'AGENTS.md'), '# Rules __PLUGIN_ROOT__\n');
    fs.copyFileSync(opencodePluginPath, path.join(fixtureRoot, '.opencode', 'plugins', 'owo-harness.mjs'));
    copyJsLib(fixtureRoot);
    fs.writeFileSync(
      path.join(fixtureRoot, 'skills', 'trailing-space', 'SKILL.md'),
      '---\nname: trailing-space\ndescription: "with spaces"\n---   \n\nBody text\n',
    );
    fs.writeFileSync(
      path.join(fixtureRoot, 'skills', 'bodyless', 'SKILL.md'),
      '---\nname: bodyless\ndescription: "no body"\n---',
    );
    const fixtureMod = await import(
      pathToFileURL(path.join(fixtureRoot, '.opencode', 'plugins', 'owo-harness.mjs')).href,
    );
    const parsedSkills = [];
    await fixtureMod.default.setup({
      skill: { transform: async (fn) => fn({ add: (s) => parsedSkills.push(s) }) },
      session: { hook: async () => {} },
      tool: { hook: async () => {} },
    });
    const byName = Object.fromEntries(parsedSkills.map((s) => [s.name, s]));
    assert.equal(byName['trailing-space'].description, 'with spaces');
    assert.equal(byName['trailing-space'].content, 'Body text');
    assert.equal(byName['bodyless'].description, 'no body');
    assert.equal(byName['bodyless'].content, '');
  });
});

describe('Pi extension owo-guard.ts behavioral & fail-closed matrix', { skip: skipTsTests }, () => {
  it('enforces RULE-036/039/033/035, subagent mode, ponytail rules, session_start, and fail-closed', async () => {
    const mod = await import(pathToFileURL(piGuardPath).href);
    assert.equal(typeof mod.default, 'function');

    const handlers = Object.create(null);
    mod.default({ on: (ev, fn) => { handlers[ev] = fn; } });
    assert.equal(typeof handlers.tool_call, 'function');
    assert.equal(typeof handlers.before_agent_start, 'function');
    assert.equal(typeof handlers.session_start, 'function');

    const piHome = path.join(scratchRoot, 'pi-guard-home');
    const piOwo = path.join(piHome, '.owo');
    const piProj = path.join(scratchRoot, 'pi-guard-proj');
    const piRefRepo = path.join(piOwo, 'repos', 'ref-repo');
    const piPonytailDir = path.join(piOwo, 'packs', 'ponytail');
    const piBin = path.join(scratchRoot, 'pi-guard-bin');

    fs.mkdirSync(path.join(piHome, '.ssh'), { recursive: true });
    fs.mkdirSync(path.join(piHome, '.aws'), { recursive: true });
    fs.mkdirSync(piRefRepo, { recursive: true });
    fs.mkdirSync(piPonytailDir, { recursive: true });
    fs.mkdirSync(path.join(piProj, 'src'), { recursive: true });
    fs.mkdirSync(piBin, { recursive: true });

    fs.writeFileSync(path.join(piHome, '.ssh', 'id_rsa'), 'PRIVATE\n');
    fs.writeFileSync(path.join(piHome, '.aws', 'credentials'), 'KEY\n');
    fs.writeFileSync(path.join(piRefRepo, 'README.md'), '# ref\n');
    fs.writeFileSync(path.join(piProj, 'src', 'app.js'), 'export const ok = 1;\n');
    fs.writeFileSync(path.join(piOwo, 'machine.env'), 'BRANCH_HANDLE=cde\n');
    fs.writeFileSync(path.join(piPonytailDir, 'AGENTS.md'), '# Ponytail Sentinel Rules\nKeep diffs tiny.\n');
    fs.writeFileSync(
      path.join(piBin, 'gh'),
      `#!/bin/bash
if [ "\${1:-}" = "issue" ] && [ "\${2:-}" = "view" ]; then
  case "\${3:-}" in
    70) printf 'enhancement\\nrunbook:07-pr\\n'; exit 0 ;;
    99) printf 'enhancement\\nready-for-agent\\n'; exit 0 ;;
    *) echo "gh: not found" >&2; exit 1 ;;
  esac
fi
exit 0
`,
      { mode: 0o755 },
    );

    execFileSync('git', ['init', '-q', '-b', 'main', piProj]);
    execFileSync('git', ['-C', piProj, 'config', 'user.email', 'test@example.com']);
    execFileSync('git', ['-C', piProj, 'config', 'user.name', 'Test']);
    execFileSync('git', ['-C', piProj, 'add', '.']);
    execFileSync('git', ['-C', piProj, 'commit', '-q', '-m', 'init']);

    const prevEnv = {
      HOME: process.env.HOME,
      OWO_HOME: process.env.OWO_HOME,
      PATH: process.env.PATH,
      PLUGIN_ROOT: process.env.PLUGIN_ROOT,
      CLAUDE_PLUGIN_ROOT: process.env.CLAUDE_PLUGIN_ROOT,
      CODEX_PLUGIN_ROOT: process.env.CODEX_PLUGIN_ROOT,
      OWO_PI_SUBAGENT: process.env.OWO_PI_SUBAGENT,
    };
    process.env.HOME = piHome;
    process.env.OWO_HOME = piOwo;
    process.env.PATH = `${piBin}:${prevEnv.PATH || ''}`;
    delete process.env.PLUGIN_ROOT;
    delete process.env.CLAUDE_PLUGIN_ROOT;
    delete process.env.CODEX_PLUGIN_ROOT;
    delete process.env.OWO_PI_SUBAGENT;

    try {
      const driverPrompt = await handlers.before_agent_start({ systemPrompt: 'BASE_PROMPT' }, { cwd: piProj });
      assert.ok(driverPrompt.systemPrompt.startsWith('BASE_PROMPT\n\n'));
      assert.ok(!driverPrompt.systemPrompt.includes('__PLUGIN_ROOT__'));
      assert.ok(driverPrompt.systemPrompt.includes(path.join(repoRoot, 'guides', 'programming.md')));
      assert.ok(driverPrompt.systemPrompt.includes('## Workflow'));
      assert.ok(driverPrompt.systemPrompt.includes('RULE-003'));
      assert.ok(driverPrompt.systemPrompt.includes('Ponytail Sentinel Rules'));

      const arrayPrompt = await handlers.before_agent_start({ systemPrompt: ['BASE_PART'] }, { cwd: piProj });
      assert.equal(arrayPrompt.systemPrompt.length, 2);
      assert.equal(arrayPrompt.systemPrompt[0], 'BASE_PART');
      assert.ok(!arrayPrompt.systemPrompt[1].includes('__PLUGIN_ROOT__'));

      process.env.OWO_PI_SUBAGENT = '1';
      const subPrompt = await handlers.before_agent_start({ systemPrompt: 'SUB_BASE' }, { cwd: piProj });
      assert.ok(!subPrompt.systemPrompt.includes('## Workflow'));
      assert.ok(!subPrompt.systemPrompt.includes('RULE-003'));
      assert.ok(!subPrompt.systemPrompt.includes('RULE-009'));
      assert.ok(subPrompt.systemPrompt.includes('## Judgment'));
      assert.ok(subPrompt.systemPrompt.includes('Ponytail Sentinel Rules'));
      delete process.env.OWO_PI_SUBAGENT;

      fs.unlinkSync(path.join(piPonytailDir, 'AGENTS.md'));
      const noPonytailPrompt = await handlers.before_agent_start({ systemPrompt: 'BASE' }, { cwd: piProj });
      assert.ok(!noPonytailPrompt.systemPrompt.includes('Ponytail Sentinel Rules'));

      const invokeTool = async (toolName, input, cwd = piProj) => {
        const snap = input && typeof input === 'object' ? structuredClone(input) : input;
        try {
          return await handlers.tool_call({ toolName, input }, { cwd });
        } finally {
          if (input && typeof input === 'object') {
            assert.deepEqual(input, snap);
          }
        }
      };

      assertBlocked(await invokeTool('read', { path: '~/.ssh/id_rsa' }), /RULE-036/, 'read ssh');
      assertBlocked(await invokeTool('read', { path: path.join(piProj, '.env') }), /RULE-036/, 'read env');
      assertBlocked(await invokeTool('read', { path: '@.env' }), /RULE-036/, 'read @.env');
      assertBlocked(await invokeTool('read', { path: '@~/.aws/credentials' }), /RULE-036/, 'read @aws');
      assertBlocked(await invokeTool('grep', { pattern: 'SECRET', glob: '**/.env', path: piProj }), /RULE-036/, 'grep glob');
      assertBlocked(await invokeTool('grep', { pattern: 'SECRET', include: '**/.env', path: piProj }), /RULE-036/, 'grep include');
      assertBlocked(await invokeTool('find', { pattern: '*', path: path.join(piHome, '.aws') }), /RULE-036/, 'find aws');
      assertBlocked(await invokeTool('ls', { path: path.join(piHome, '.ssh') }), /RULE-036/, 'ls ssh');
      assertBlocked(await invokeTool('ls', {}, path.join(piHome, '.ssh')), /RULE-036/, 'ls cwd ssh');
      assertBlocked(await invokeTool('bash', { command: 'cat .env' }), /RULE-036/, 'bash env');
      assertBlocked(await invokeTool('bash', { command: 'cat ~/.ssh/id_rsa' }), /RULE-036/, 'bash ssh');
      assertBlocked(await invokeTool('bash', { command: 'cat id_rsa', workdir: '~/.ssh' }), /RULE-036/, 'bash tilde workdir');

      process.env.CLAUDE_PLUGIN_ROOT = piProj;
      process.env.CODEX_PLUGIN_ROOT = piProj;
      for (const writeTool of ['write', 'edit']) {
        assertBlocked(await invokeTool(writeTool, { path: path.join(piRefRepo, 'README.md') }), /RULE-039/, `${writeTool} repos`);
        assertBlocked(await invokeTool(writeTool, { path: `@${path.join(piRefRepo, 'README.md')}` }), /RULE-039/, `${writeTool} @repos`);
        assertBlocked(await invokeTool(writeTool, { path: path.join(repoRoot, 'rules', 'AGENTS.md') }), /RULE-039/, `${writeTool} pluginRoot`);
        assertBlocked(await invokeTool(writeTool, { path: `@${path.join(repoRoot, 'rules', 'AGENTS.md')}` }), /RULE-039/, `${writeTool} @pluginRoot`);
      }
      delete process.env.CLAUDE_PLUGIN_ROOT;
      delete process.env.CODEX_PLUGIN_ROOT;

      assertBlocked(await invokeTool('bash', { command: 'git commit --allow-empty -m "nope"' }), /RULE-035/, 'commit main');
      assertBlocked(await invokeTool('run_command', { command: 'git commit --allow-empty -m "nope"' }), /RULE-035/, 'run_command main');
      assertBlocked(await invokeTool('bash', { command: 'git push origin main' }), /RULE-035/, 'push main');
      assertBlocked(await invokeTool('bash', { command: 'git switch -c wrong-branch' }), /RULE-033/, 'bad branch');
      assertBlocked(await invokeTool('bash', { command: 'gh issue close 70' }), /ticket-close\.sh/, 'bare gh close');

      assertBlocked(await invokeTool('read', { path: path.join(piProj, 'src', 'app.js'), file_path: '~/.ssh/id_rsa' }), /conflicting tool arguments/, 'path vs file_path');
      assertBlocked(await invokeTool('read', { filePath: path.join(piProj, 'src', 'app.js'), file_path: '~/.ssh/id_rsa' }), /conflicting tool arguments/, 'filePath vs file_path');
      assertBlocked(await invokeTool('read', { path: path.join(piProj, 'src', 'app.js'), Path: '~/.ssh/id_rsa' }), /conflicting tool arguments/, 'path vs Path');
      assertBlocked(await invokeTool('read', { file_path: path.join(piProj, 'src', 'app.js'), Path: '~/.ssh/id_rsa' }), /conflicting tool arguments/, 'file_path vs Path');
      assertBlocked(await invokeTool('bash', { command: 'git status', workdir: piProj, cwd: piHome }), /conflicting tool arguments/, 'workdir vs cwd');
      assertBlocked(await invokeTool('bash', { command: 'git commit -m bypass', workdir: '', cwd: '/tmp' }), /conflicting tool arguments/, 'empty workdir vs cwd');
      assertBlocked(await invokeTool('bash', { command: '', CommandLine: 'git commit -m x' }), /conflicting tool arguments/, 'command vs CommandLine');
      assertBlocked(await invokeTool('bash', { command: 'git status', workdir: 123 }), /fail-closed/, 'non-string workdir');
      assertBlocked(
        await handlers.tool_call({ toolName: 'read', input: null, args: { path: '~/.ssh/id_rsa' } }, { cwd: piProj }),
        /RULE-036/,
        'null input falls back to args',
      );
      assertBlocked(await invokeTool('bash', 'cat ~/.ssh/id_rsa'), /fail-closed/, 'non-object input');
      assertBlocked(await handlers.tool_call({ toolName: '', input: {} }, { cwd: piProj }), /fail-closed/, 'empty toolName');

      assertAllowed(await invokeTool('read', { path: path.join(piProj, 'src', 'app.js') }), 'allowed read');
      assertAllowed(await invokeTool('read', { path: `@${path.join(piProj, 'src', 'app.js')}` }), 'allowed @read');
      assertAllowed(await invokeTool('bash', { command: 'git status', workdir: `${piProj}/`, cwd: piProj }), 'allowed cwd slash');
      assertAllowed(await invokeTool('write', { path: path.join(piProj, 'src', 'app.js') }), 'allowed write');
      assertAllowed(await invokeTool('edit', { path: path.join(piProj, 'src', 'app.js') }), 'allowed edit');
      assertAllowed(await invokeTool('grep', { pattern: 'ok', glob: '*.js', path: piProj }), 'allowed grep');
      assertAllowed(await invokeTool('find', { pattern: '*.js', path: piProj }), 'allowed find');
      assertAllowed(await invokeTool('ls', { path: piProj }), 'allowed ls');
      assertAllowed(await invokeTool('bash', { command: 'git status' }), 'allowed git status');
      assertAllowed(await invokeTool('bash', { command: 'git switch -c cde/ok-branch' }), 'allowed handle branch');
      assertAllowed(await invokeTool('bash', { command: 'gh issue close 99' }), 'allowed non-runbook close');
      assertAllowed(await invokeTool('constructor', { path: path.join(piProj, 'src', 'app.js') }), 'prototype toolName');

      await handlers.session_start({}, { cwd: piProj });

      const makePiFixture = (name, secretBody, gitBody, sessionChecksBody = null) => {
        const dir = path.join(scratchRoot, `pi-fail-${name}`);
        fs.mkdirSync(path.join(dir, 'rules'), { recursive: true });
        fs.mkdirSync(path.join(dir, 'scripts'), { recursive: true });
        fs.mkdirSync(path.join(dir, '.pi', 'extensions'), { recursive: true });
        fs.writeFileSync(path.join(dir, 'package.json'), '{"type":"module"}\n');
        fs.writeFileSync(path.join(dir, 'rules', 'AGENTS.md'), '# Rules __PLUGIN_ROOT__\n\n## Workflow\nDriver only\n\n## Judgment\nKeep going\n');
        fs.copyFileSync(piGuardPath, path.join(dir, '.pi', 'extensions', 'owo-guard.ts'));
        copyJsLib(dir);
        if (secretBody !== null) fs.writeFileSync(path.join(dir, 'scripts', 'secret-guard.sh'), secretBody, { mode: 0o755 });
        if (gitBody !== null) fs.writeFileSync(path.join(dir, 'scripts', 'git-guard.sh'), gitBody, { mode: 0o755 });
        if (sessionChecksBody !== null) fs.writeFileSync(path.join(dir, 'scripts', 'session-checks.sh'), sessionChecksBody, { mode: 0o755 });
        return path.join(dir, '.pi', 'extensions', 'owo-guard.ts');
      };

      const failCases = [
        ['missing-secret', null, '#!/bin/bash\nexit 0\n', 'read', { path: 'a.txt' }],
        ['missing-git', '#!/bin/bash\nprintf "{}\\n"\n', null, 'bash', { command: 'echo hi' }],
        ['nonzero-secret', '#!/bin/bash\necho boom >&2\nexit 1\n', '#!/bin/bash\nexit 0\n', 'read', { path: 'a.txt' }],
        ['nonzero-git', '#!/bin/bash\nprintf "{}\\n"\n', '#!/bin/bash\necho boom >&2\nexit 2\n', 'bash', { command: 'echo hi' }],
        ['empty-secret', '#!/bin/bash\nexit 0\n', '#!/bin/bash\nexit 0\n', 'read', { path: 'a.txt' }],
        ['malformed-secret', '#!/bin/bash\nprintf "not-json\\n"\n', '#!/bin/bash\nexit 0\n', 'read', { path: 'a.txt' }],
        ['malformed-git', '#!/bin/bash\nprintf "{}\\n"\n', '#!/bin/bash\nprintf "not-json\\n"\n', 'bash', { command: 'echo hi' }],
        ['unexpected-secret', '#!/bin/bash\nprintf "{\\"ok\\":true}\\n"\n', '#!/bin/bash\nexit 0\n', 'read', { path: 'a.txt' }],
        ['timeout-secret', '#!/bin/bash\nsleep 10\n', '#!/bin/bash\nexit 0\n', 'read', { path: 'a.txt' }],
      ];

      await Promise.all(
        failCases.map(async ([name, secretBody, gitBody, toolName, input]) => {
          const fixPath = makePiFixture(name, secretBody, gitBody);
          const fixMod = await import(pathToFileURL(fixPath).href);
          const fixHandlers = Object.create(null);
          fixMod.default({ on: (ev, fn) => { fixHandlers[ev] = fn; } });
          const res = await fixHandlers.tool_call({ toolName, input }, { cwd: scratchRoot });
          assertBlocked(res, /fail-closed/, `Pi fail-closed ${name}`);
          if (name === 'timeout-secret') {
            assert.match(res.reason, /timed out/);
          }
        }),
      );

      const scSentinel = path.join(scratchRoot, 'pi-session-checks.log');
      const sq = (s) => `'${s.replace(/'/g, "'\\''")}'`;
      const scFixture = makePiFixture(
        'session-checks',
        '#!/bin/bash\nprintf "{}\\n"\n',
        '#!/bin/bash\nexit 0\n',
        `#!/bin/bash
printf '%s\\n' "$*" >> ${sq(scSentinel)}
printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"Pi drift note"}}\\n'
`,
      );
      const scMod = await import(pathToFileURL(scFixture).href);
      const scHandlers = Object.create(null);
      scMod.default({ on: (ev, fn) => { scHandlers[ev] = fn; } });

      process.env.OWO_PI_SUBAGENT = '1';
      await scHandlers.session_start({}, { cwd: scratchRoot });
      assert.equal(fs.existsSync(scSentinel), false);

      delete process.env.OWO_PI_SUBAGENT;
      const notices = [];
      await scHandlers.session_start({}, {
        cwd: scratchRoot,
        ui: { notify: (msg, level) => notices.push({ msg, level }) },
      });
      assert.equal(fs.readFileSync(scSentinel, 'utf8').trim(), 'pi');
      assert.deepEqual(notices, [{ msg: 'Pi drift note', level: 'info' }]);

      const turn1 = await scHandlers.before_agent_start({ systemPrompt: 'BASE' }, { cwd: scratchRoot });
      assert.ok(turn1.systemPrompt.includes('Pi drift note'));
      const turn2 = await scHandlers.before_agent_start({ systemPrompt: 'BASE' }, { cwd: scratchRoot });
      assert.ok(!turn2.systemPrompt.includes('Pi drift note'));
    } finally {
      for (const [key, val] of Object.entries(prevEnv)) {
        if (val === undefined) delete process.env[key];
        else process.env[key] = val;
      }
    }
  });
});
