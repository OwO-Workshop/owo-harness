// OwO Harness Pi extension (zero npm dependencies, Node built-ins only).
// Enforces fail-closed PreToolUse guards (RULE-036/039/033/035), injects expanded
// rules/AGENTS.md (stripping ## Workflow on OWO_PI_SUBAGENT=1), and runs driver-only
// local session checks on session_start.

import { spawn } from 'node:child_process';
import type { ChildProcess } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

interface PiToolCallEvent {
  toolName?: unknown;
  tool?: unknown;
  name?: unknown;
  input?: unknown;
  args?: unknown;
  cwd?: unknown;
}

interface PiBeforeAgentStartEvent {
  systemPrompt?: string | string[];
}

interface PiSessionStartEvent {
  cwd?: unknown;
}

interface PiContext {
  cwd?: unknown;
  ui?: {
    notify?: (message: string, level?: string) => void;
  };
}

interface PiToolCallResult {
  block: true;
  reason: string;
}

interface PiBeforeAgentStartResult {
  systemPrompt: string | string[];
}

interface PiExtensionAPI {
  on(
    eventName: 'tool_call',
    handler: (
      event: PiToolCallEvent,
      ctx?: PiContext,
    ) => Promise<PiToolCallResult | void> | PiToolCallResult | void,
  ): void;
  on(
    eventName: 'before_agent_start',
    handler: (
      event: PiBeforeAgentStartEvent,
      ctx?: PiContext,
    ) => Promise<PiBeforeAgentStartResult | void> | PiBeforeAgentStartResult | void,
  ): void;
  on(
    eventName: 'session_start',
    handler: (event: PiSessionStartEvent, ctx?: PiContext) => Promise<void> | void,
  ): void;
}

interface GuardPayload {
  cwd: string;
  tool_name: string;
  tool_input: Record<string, unknown>;
}

const currentDir = path.dirname(fileURLToPath(import.meta.url));
const pluginRoot = path.resolve(currentDir, '../..');
const rulesFilePath = path.join(pluginRoot, 'rules', 'AGENTS.md');
const secretGuardPath = path.join(pluginRoot, 'scripts', 'secret-guard.sh');
const gitGuardPath = path.join(pluginRoot, 'scripts', 'git-guard.sh');
const sessionChecksPath = path.join(pluginRoot, 'scripts', 'session-checks.sh');
const GUARD_TIMEOUT_MS = 5000;
const WORKFLOW_SECTION_RE = /^## Workflow[ \t]*(?:\r?\n|$)[\s\S]*?(?=^#{1,2} |(?![\s\S]))/gm;
const PATH_KEYS = [
  'path',
  'file_path',
  'Path',
  'notebook_path',
  'AbsolutePath',
  'TargetFile',
  'SearchPath',
  'SearchDirectory',
] as const;

const PI_TOOL_MAP: Record<string, string> = Object.freeze(
  Object.assign(Object.create(null) as Record<string, string>, {
    bash: 'Bash',
    shell: 'Bash',
    run_command: 'Bash',
    read: 'Read',
    write: 'Write',
    edit: 'Edit',
    multiedit: 'MultiEdit',
    notebookedit: 'NotebookEdit',
    grep: 'Grep',
    find: 'Glob',
    glob: 'Glob',
    ls: 'Glob',
    list: 'Glob',
    patch: 'apply_patch',
    apply_patch: 'apply_patch',
  }),
);

function stripTrailingSlashes(candidate: string): string {
  let result = candidate;
  while (result.length > 1 && result.endsWith('/')) {
    result = result.slice(0, -1);
  }
  return result;
}

function pathExistsOrSymlink(targetPath: string): boolean {
  try {
    fs.lstatSync(targetPath);
    return true;
  } catch (error) {
    if (error && typeof error === 'object' && 'code' in error && error.code === 'ENOENT') {
      return false;
    }
    const detail = error instanceof Error ? error.message : String(error);
    process.stderr.write(`owo-guard: failed to stat ${targetPath}: ${detail}\n`);
    return false;
  }
}

function safeHomedir(): string {
  if (process.env.HOME && process.env.HOME.length > 0) {
    return process.env.HOME;
  }
  try {
    return os.homedir();
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    process.stderr.write(`owo-guard: failed to resolve home directory: ${detail}\n`);
    return '';
  }
}

function resolveOwoHome(): string | null {
  if (process.env.OWO_HOME && process.env.OWO_HOME.length > 0) {
    return stripTrailingSlashes(process.env.OWO_HOME);
  }
  const homeDir = safeHomedir();
  if (!homeDir) return null;
  const dotOwo = path.join(homeDir, '.owo');
  if (pathExistsOrSymlink(dotOwo)) return dotOwo;
  const legacyContext = path.join(homeDir, 'context');
  if (pathExistsOrSymlink(legacyContext)) return legacyContext;
  return dotOwo;
}

function stripDriverWorkflow(text: string): string {
  return text.replace(WORKFLOW_SECTION_RE, '').replace(/\n{3,}/g, '\n\n');
}

function loadPonytailRules(): string | null {
  const owoHome = resolveOwoHome();
  if (!owoHome) return null;
  const ponytailPath = path.join(owoHome, 'packs', 'ponytail', 'AGENTS.md');
  try {
    const content = fs.readFileSync(ponytailPath, 'utf8').trim();
    return content.length > 0 ? content : null;
  } catch (error) {
    if (error && typeof error === 'object' && 'code' in error && error.code === 'ENOENT') {
      return null;
    }
    const detail = error instanceof Error ? error.message : String(error);
    process.stderr.write(`owo-guard: failed to read ${ponytailPath}: ${detail}\n`);
    return null;
  }
}

function loadInjectedRules(isSubagent: boolean): string {
  let rawRules: string;
  try {
    rawRules = fs.readFileSync(rulesFilePath, 'utf8');
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    throw new Error(`owo-guard: failed to read rules at ${rulesFilePath}: ${detail}`, {
      cause: error,
    });
  }
  const selected = isSubagent ? stripDriverWorkflow(rawRules) : rawRules;
  const expanded = selected.replaceAll('__PLUGIN_ROOT__', pluginRoot).trimEnd();
  const ponytailRules = loadPonytailRules();
  return ponytailRules ? `${expanded}\n\n${ponytailRules}\n` : `${expanded}\n`;
}

function resolveWorkdir(rawWorkdir: string, baseCwd: string): string {
  const homeDir = safeHomedir();
  let expanded = rawWorkdir;
  if (expanded === '~' && homeDir) {
    expanded = homeDir;
  } else if (expanded.startsWith('~/') && homeDir) {
    expanded = path.join(homeDir, expanded.slice(2));
  } else if (expanded.startsWith('~')) {
    return stripTrailingSlashes(expanded);
  }
  const resolved = path.isAbsolute(expanded)
    ? path.normalize(expanded)
    : path.resolve(baseCwd, expanded);
  return stripTrailingSlashes(resolved);
}

function copyAliasKey(
  toolInput: Record<string, unknown>,
  camelKey: string,
  snakeKey: string,
): void {
  if (toolInput[camelKey] === undefined) return;
  assertNoConflict(toolInput, camelKey, snakeKey);
  toolInput[snakeKey] = toolInput[camelKey];
}

function assertNoConflict(
  toolInput: Record<string, unknown>,
  keyA: string,
  keyB: string,
): void {
  if (
    toolInput[keyA] !== undefined &&
    toolInput[keyB] !== undefined &&
    toolInput[keyA] !== toolInput[keyB]
  ) {
    throw new Error(
      `owo-guard: conflicting tool arguments '${keyA}' and '${keyB}' (fail-closed)`,
    );
  }
}

function resolveEventCwd(event: PiToolCallEvent | PiSessionStartEvent | undefined, ctx?: PiContext): string {
  if (typeof ctx?.cwd === 'string' && ctx.cwd.length > 0) return ctx.cwd;
  if (typeof event?.cwd === 'string' && event.cwd.length > 0) return event.cwd;
  return process.cwd();
}

function buildGuardPayload(event: PiToolCallEvent | undefined, ctx?: PiContext): GuardPayload {
  if (!event || typeof event !== 'object') {
    throw new Error('owo-guard: missing tool_call event (fail-closed)');
  }

  const rawTool = event.toolName ?? event.tool ?? event.name;
  if (typeof rawTool !== 'string' || rawTool.trim().length === 0) {
    throw new Error('owo-guard: missing or invalid toolName (fail-closed)');
  }
  const normalizedTool = rawTool.trim();
  const toolName = PI_TOOL_MAP[normalizedTool.toLowerCase()] ?? normalizedTool;

  let cwd = resolveEventCwd(event, ctx);
  const rawArgs = event.input ?? event.args;

  let toolInput: Record<string, unknown>;
  if (rawArgs === undefined || rawArgs === null) {
    toolInput = {};
  } else if (typeof rawArgs === 'object' && !Array.isArray(rawArgs)) {
    const rawRecord = rawArgs as Record<string, unknown>;
    toolInput = { ...rawRecord };
    copyAliasKey(toolInput, 'filePath', 'file_path');
    copyAliasKey(toolInput, 'notebookPath', 'notebook_path');
    copyAliasKey(toolInput, 'include', 'glob');
    copyAliasKey(toolInput, 'patchText', 'input');
    assertNoConflict(toolInput, 'path', 'file_path');
    assertNoConflict(toolInput, 'path', 'Path');
    assertNoConflict(toolInput, 'file_path', 'Path');
    assertNoConflict(toolInput, 'command', 'CommandLine');

    const cwdAliases: Array<[string, string]> = [];
    for (const key of ['workdir', 'cwd', 'Cwd'] as const) {
      const value = rawRecord[key];
      if (value === undefined) continue;
      if (typeof value !== 'string') {
        throw new Error(`owo-guard: tool argument '${key}' must be a string (fail-closed)`);
      }
      if (value.length > 0) {
        cwdAliases.push([key, resolveWorkdir(value, cwd)]);
      }
    }
    if (cwdAliases.length > 0) {
      const [firstKey, firstResolved] = cwdAliases[0];
      for (const [otherKey, otherResolved] of cwdAliases.slice(1)) {
        if (otherResolved !== firstResolved) {
          throw new Error(
            `owo-guard: conflicting tool arguments '${firstKey}' and '${otherKey}' (fail-closed)`,
          );
        }
      }
      cwd = firstResolved;
      toolInput.Cwd = firstResolved;
    }
  } else {
    throw new Error('owo-guard: tool input must be an object (fail-closed)');
  }

  return { cwd, tool_name: toolName, tool_input: toolInput };
}

function parseGuardResponse(
  scriptName: string,
  stdout: string,
  allowEmptyStdout: boolean,
): void {
  const trimmed = stdout.trim();
  if (trimmed === '{}' || (allowEmptyStdout && trimmed === '')) {
    return;
  }
  if (trimmed === '') {
    throw new Error(`owo-guard: ${scriptName} returned empty stdout (fail-closed)`);
  }

  let parsed: unknown;
  try {
    parsed = JSON.parse(trimmed);
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    throw new Error(`owo-guard: ${scriptName} returned malformed JSON: ${detail} (fail-closed)`, {
      cause: error,
    });
  }

  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new Error(`owo-guard: ${scriptName} returned non-object JSON (fail-closed)`);
  }

  const record = parsed as Record<string, unknown>;
  const hookOut =
    record.hookSpecificOutput &&
    typeof record.hookSpecificOutput === 'object' &&
    !Array.isArray(record.hookSpecificOutput)
      ? (record.hookSpecificOutput as Record<string, unknown>)
      : undefined;

  const decision =
    hookOut?.permissionDecision ?? record.permissionDecision ?? record.decision;

  if (decision === 'deny') {
    const reason =
      hookOut?.permissionDecisionReason ||
      record.permissionDecisionReason ||
      record.reason ||
      `${scriptName} denied tool call`;
    throw new Error(String(reason));
  }

  throw new Error(`owo-guard: ${scriptName} returned unexpected response (fail-closed)`);
}

function terminateChild(child: ChildProcess): void {
  if (child.pid) {
    try {
      process.kill(-child.pid, 'SIGKILL');
      return;
    } catch (error) {
      if (!error || typeof error !== 'object' || !('code' in error) || error.code !== 'ESRCH') {
        child.kill('SIGKILL');
      }
      return;
    }
  }
  child.kill('SIGKILL');
}

function destroyStreams(child: ChildProcess): void {
  child.stdin?.destroy();
  child.stdout?.destroy();
  child.stderr?.destroy();
}

function guardChildEnv(): NodeJS.ProcessEnv {
  return {
    ...process.env,
    PLUGIN_ROOT: pluginRoot,
    CLAUDE_PLUGIN_ROOT: '',
    CODEX_PLUGIN_ROOT: '',
  };
}

function spawnScript(
  scriptPath: string,
  args: string[],
  stdinPayload: string,
): Promise<{ code: number | null; signal: NodeJS.Signals | null; stdout: string; stderr: string }> {
  const scriptName = path.basename(scriptPath);
  return new Promise((resolve, reject) => {
    let settled = false;
    const child = spawn('bash', [scriptPath, ...args], {
      stdio: ['pipe', 'pipe', 'pipe'],
      detached: true,
      env: guardChildEnv(),
    });

    const stdoutChunks: Buffer[] = [];
    const stderrChunks: Buffer[] = [];

    const finish = (
      error: Error | null,
      result?: { code: number | null; signal: NodeJS.Signals | null; stdout: string; stderr: string },
    ): void => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (error) {
        reject(error);
      } else if (result) {
        resolve(result);
      }
    };

    const timer = setTimeout(() => {
      terminateChild(child);
      destroyStreams(child);
      finish(
        new Error(
          `owo-guard: ${scriptName} timed out after ${GUARD_TIMEOUT_MS}ms (fail-closed)`,
        ),
      );
    }, GUARD_TIMEOUT_MS);

    child.stdout.on('data', (chunk: Buffer) => stdoutChunks.push(chunk));
    child.stderr.on('data', (chunk: Buffer) => stderrChunks.push(chunk));
    child.stdin.on('error', (error: NodeJS.ErrnoException) => {
      if (error && error.code === 'EPIPE') return;
      terminateChild(child);
      destroyStreams(child);
      finish(
        new Error(`owo-guard: ${scriptName} stdin error: ${error.message} (fail-closed)`, {
          cause: error,
        }),
      );
    });

    child.on('error', (error: Error) => {
      finish(
        new Error(`owo-guard: failed to spawn ${scriptName}: ${error.message} (fail-closed)`, {
          cause: error,
        }),
      );
    });

    child.on('close', (code, signal) => {
      finish(null, {
        code,
        signal,
        stdout: Buffer.concat(stdoutChunks).toString('utf8'),
        stderr: Buffer.concat(stderrChunks).toString('utf8').trim(),
      });
    });

    child.stdin.end(stdinPayload);
  });
}

async function runGuardScript(
  scriptPath: string,
  payloadJson: string,
  options: { allowEmptyStdout: boolean },
): Promise<void> {
  const scriptName = path.basename(scriptPath);
  const { code, signal, stdout, stderr } = await spawnScript(scriptPath, ['claude'], payloadJson);
  if (code !== 0) {
    const detail = stderr ? `: ${stderr}` : signal ? ` (signal ${signal})` : '';
    throw new Error(
      `owo-guard: ${scriptName} exited with code ${code ?? 'null'}${detail} (fail-closed)`,
    );
  }
  parseGuardResponse(scriptName, stdout, options.allowEmptyStdout);
}

function stripLeadingAtPaths(payload: GuardPayload): GuardPayload | null {
  let changed = false;
  const nextInput: Record<string, unknown> = { ...payload.tool_input };
  for (const key of PATH_KEYS) {
    const value = nextInput[key];
    if (typeof value === 'string' && value.startsWith('@') && value.length > 1) {
      nextInput[key] = value.slice(1);
      changed = true;
    }
  }
  return changed ? { ...payload, tool_input: nextInput } : null;
}

async function enforceToolGuards(event: PiToolCallEvent | undefined, ctx?: PiContext): Promise<void> {
  const payload = buildGuardPayload(event, ctx);
  const payloadJson = JSON.stringify(payload);
  await runGuardScript(secretGuardPath, payloadJson, { allowEmptyStdout: false });
  const atStripped = stripLeadingAtPaths(payload);
  if (atStripped) {
    await runGuardScript(secretGuardPath, JSON.stringify(atStripped), {
      allowEmptyStdout: false,
    });
  }
  if (payload.tool_name === 'Bash') {
    await runGuardScript(gitGuardPath, payloadJson, { allowEmptyStdout: true });
  }
}

async function runSessionChecks(cwd: string): Promise<string | null> {
  try {
    const { code, signal, stdout, stderr } = await spawnScript(
      sessionChecksPath,
      ['pi'],
      JSON.stringify({ cwd }),
    );
    if (code !== 0) {
      // Wave 1 (#185) adds `pi` mode to scripts/session-checks.sh; skip quietly if not yet present.
      if (code === 2 && stderr.includes("invalid mode 'pi'")) {
        return null;
      }
      const detail = stderr ? `: ${stderr}` : signal ? ` (signal ${signal})` : '';
      process.stderr.write(`owo-guard: session-checks.sh exited with code ${code ?? 'null'}${detail}\n`);
      return null;
    }
    const trimmed = stdout.trim();
    if (!trimmed || trimmed === '{}') return null;
    const parsed: unknown = JSON.parse(trimmed);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      process.stderr.write('owo-guard: session-checks.sh returned non-object JSON\n');
      return null;
    }
    const record = parsed as Record<string, unknown>;
    const hookOut =
      record.hookSpecificOutput &&
      typeof record.hookSpecificOutput === 'object' &&
      !Array.isArray(record.hookSpecificOutput)
        ? (record.hookSpecificOutput as Record<string, unknown>)
        : undefined;
    const note =
      hookOut?.additionalContext ?? record.additionalContext ?? record.systemMessage;
    return typeof note === 'string' && note.trim().length > 0 ? note.trim() : null;
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    process.stderr.write(`owo-guard: session-checks.sh failed: ${detail}\n`);
    return null;
  }
}

export default function owoGuardExtension(pi: PiExtensionAPI): void {
  let pendingSessionNote: string | null = null;

  pi.on('tool_call', async (event, ctx) => {
    try {
      await enforceToolGuards(event, ctx);
    } catch (error) {
      const reason =
        error instanceof Error && error.message
          ? error.message
          : 'owo-guard: tool call blocked (fail-closed)';
      return { block: true, reason };
    }
  });

  pi.on('before_agent_start', async (event) => {
    const isSubagent = process.env.OWO_PI_SUBAGENT === '1';
    const rulesBlock = loadInjectedRules(isSubagent);
    const note = pendingSessionNote;
    pendingSessionNote = null;
    const injected = note ? `${rulesBlock}\n${note}\n` : rulesBlock;

    if (Array.isArray(event?.systemPrompt)) {
      return { systemPrompt: [...event.systemPrompt, injected] };
    }
    const base =
      typeof event?.systemPrompt === 'string' && event.systemPrompt.length > 0
        ? `${event.systemPrompt}\n\n`
        : '';
    return { systemPrompt: `${base}${injected}` };
  });

  pi.on('session_start', async (event, ctx) => {
    pendingSessionNote = null;
    if (process.env.OWO_PI_SUBAGENT === '1') {
      return;
    }
    const cwd = resolveEventCwd(event, ctx);
    const note = await runSessionChecks(cwd);
    if (note) {
      pendingSessionNote = note;
      ctx?.ui?.notify?.(note, 'info');
    }
  });
}
