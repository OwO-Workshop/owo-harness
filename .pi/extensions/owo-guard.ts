// OwO Harness Pi extension (zero npm dependencies, Node built-ins only).
// Enforces fail-closed PreToolUse guards (RULE-036/039/033/035) via shared guard-bridge.mjs,
// injects expanded rules/AGENTS.md (stripping ## Workflow on OWO_PI_SUBAGENT=1), and runs
// driver-only local session checks on session_start.

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  GUARD_TIMEOUT_MS,
  enforceToolGuards,
  guardChildEnv,
} from '../../scripts/lib/js/guard-bridge.mjs';
import {
  createStderrLogger,
  isErrnoCode,
  resolveOwoHome,
  runBoundedCommand,
} from '../../scripts/lib/js/runtime-helpers.mjs';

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

const currentDir = path.dirname(fileURLToPath(import.meta.url));
const pluginRoot = path.resolve(currentDir, '../..');
const rulesFilePath = path.join(pluginRoot, 'rules', 'AGENTS.md');
const sessionChecksPath = path.join(pluginRoot, 'scripts', 'session-checks.sh');
const WORKFLOW_SECTION_RE = /^## Workflow[ \t]*(?:\r?\n|$)[\s\S]*?(?=^#{1,2} |(?![\s\S]))/gm;
const logGuardErr = createStderrLogger('owo-guard');

/** Strips the driver-only `## Workflow` section from `rules/AGENTS.md` for `OWO_PI_SUBAGENT=1` workers. */
function stripDriverWorkflow(text: string): string {
  return text.replace(WORKFLOW_SECTION_RE, '').replace(/\n{3,}/g, '\n\n');
}

/** Loads optional `$OWO_HOME/packs/ponytail/AGENTS.md` rules, returning `null` when absent or unreadable. */
function loadPonytailRules(): string | null {
  const owoHome = resolveOwoHome(process.env, logGuardErr);
  if (!owoHome) return null;
  const ponytailPath = path.join(owoHome, 'packs', 'ponytail', 'AGENTS.md');
  try {
    const content = fs.readFileSync(ponytailPath, 'utf8').trim();
    return content.length > 0 ? content : null;
  } catch (error) {
    if (isErrnoCode(error, 'ENOENT')) {
      return null;
    }
    logGuardErr(`failed to read ${ponytailPath}`, error);
    return null;
  }
}

/** Reads `rules/AGENTS.md`, strips driver workflow when `isSubagent`, expands `__PLUGIN_ROOT__`, and appends ponytail rules. */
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

/** Resolves working directory preferring Pi `ctx.cwd`, then `event.cwd`, then `process.cwd()`. */
function resolveEventCwd(
  event: PiToolCallEvent | PiSessionStartEvent | undefined,
  ctx?: PiContext,
): string {
  if (typeof ctx?.cwd === 'string' && ctx.cwd.length > 0) return ctx.cwd;
  if (typeof event?.cwd === 'string' && event.cwd.length > 0) return event.cwd;
  return process.cwd();
}

/** Validates a Pi `tool_call` event through shared `guard-bridge.mjs` fail-closed. */
async function enforcePiToolGuards(
  event: PiToolCallEvent | undefined,
  ctx?: PiContext,
): Promise<void> {
  if (!event || typeof event !== 'object') {
    throw new Error('owo-guard: missing tool_call event (fail-closed)');
  }
  await enforceToolGuards({
    pluginRoot,
    rawTool: event.toolName ?? event.tool ?? event.name,
    rawArgs: event.input ?? event.args,
    baseCwd: resolveEventCwd(event, ctx),
    prefix: 'owo-guard',
    logErr: logGuardErr,
  });
}

/** Runs local `scripts/session-checks.sh pi` for driver sessions and returns any non-empty notice text. */
async function runSessionChecks(cwd: string): Promise<string | null> {
  try {
    const res = await runBoundedCommand('bash', [sessionChecksPath, 'pi'], {
      stdin: JSON.stringify({ cwd }),
      env: guardChildEnv(pluginRoot),
      timeoutMs: GUARD_TIMEOUT_MS,
      detached: true,
      logErr: logGuardErr,
    });
    if (res.timedOut || res.error) {
      logGuardErr('session-checks.sh failed', res.error ?? 'timed out');
      return null;
    }
    const stderr = res.stderr.trim();
    if (res.code !== 0) {
      if (res.code === 2 && stderr.includes("invalid mode 'pi'")) {
        return null;
      }
      const detail = stderr ? `: ${stderr}` : res.signal ? ` (signal ${res.signal})` : '';
      process.stderr.write(`owo-guard: session-checks.sh exited with code ${res.code ?? 'null'}${detail}\n`);
      return null;
    }
    const trimmed = res.stdout.trim();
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
    logGuardErr('session-checks.sh failed', error);
    return null;
  }
}

export default function owoGuardExtension(pi: PiExtensionAPI): void {
  let pendingSessionNote: string | null = null;

  pi.on('tool_call', async (event, ctx) => {
    try {
      await enforcePiToolGuards(event, ctx);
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
