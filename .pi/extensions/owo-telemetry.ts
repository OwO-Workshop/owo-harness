// OwO Harness Pi telemetry and command extension (zero npm dependencies, Node built-ins only).
// Sets the OwO footer status badge, registers /owo-doctor and /owo-sync commands, and bridges
// Pi session telemetry into `owo ptyd session_telemetry` when OWO_SESSION_ID is set.
// Emits zero terminal escape sequences and never modifies cached plan-usage files.

import { spawn } from 'node:child_process';
import type { ChildProcess } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  CONTROL_OR_BIDI_RE,
  isExecutableFile,
  resolveOwoHome,
  runBoundedCommand,
  safeHomedir,
  terminateProcessGroup,
} from '../../scripts/lib/js/runtime-helpers.mjs';

interface PiModel {
  provider?: unknown;
  id?: unknown;
  name?: unknown;
  contextWindow?: unknown;
}

interface PiContextUsage {
  tokens?: unknown;
  usedTokens?: unknown;
  contextWindow?: unknown;
  percent?: unknown;
}

interface PiSessionManager {
  sessionId?: unknown;
  getSessionId?: () => unknown;
}

interface PiUi {
  setStatus?: (key: string, text: string | undefined) => void;
  notify?: (message: string, level?: string) => void;
}

interface PiContext {
  model?: PiModel;
  sessionManager?: PiSessionManager;
  getContextUsage?: () => PiContextUsage | null | undefined;
  ui?: PiUi;
}

interface PiMessageEvent {
  message?: unknown;
}

interface PiCommandOptions {
  description: string;
  handler: (args: string | undefined, ctx?: PiContext) => Promise<void> | void;
}

interface PiExtensionAPI {
  on(eventName: 'session_start', handler: (event: unknown, ctx?: PiContext) => Promise<void> | void): void;
  on(eventName: 'turn_start', handler: (event: unknown, ctx?: PiContext) => Promise<void> | void): void;
  on(
    eventName: 'message_end',
    handler: (event: PiMessageEvent, ctx?: PiContext) => Promise<void> | void,
  ): void;
  on(
    eventName: 'turn_end',
    handler: (event: PiMessageEvent, ctx?: PiContext) => Promise<void> | void,
  ): void;
  on(eventName: 'model_select', handler: (event: unknown, ctx?: PiContext) => Promise<void> | void): void;
  on(
    eventName: 'session_shutdown',
    handler: (event: unknown, ctx?: PiContext) => Promise<void> | void,
  ): void;
  registerCommand?(name: string, options: PiCommandOptions): void;
}

interface TokenUsagePayload {
  input?: number;
  output?: number;
  cache_read?: number;
  cache_write?: number;
  context_used?: number;
  context_window?: number;
}

interface TelemetryPayload {
  session_id: string;
  agent: 'pi';
  provider?: string;
  model?: string;
  ctx_pct?: number;
  tokens?: TokenUsagePayload;
  cost_usd?: number;
  resume_id?: string;
}

const currentDir = path.dirname(fileURLToPath(import.meta.url));
const pluginRoot = path.resolve(currentDir, '../..');
const owoSyncPath = path.join(pluginRoot, 'libexec', 'owo-sync');

const MAX_SHORT_FIELD_BYTES = 128;
const MAX_RESUME_TOKEN_BYTES = 256;
const MAX_SEEN_KEYS = 512;
const TELEMETRY_TIMEOUT_MS = 3000;
const SHUTDOWN_TIMEOUT_MS = 2000;
const COMMAND_TIMEOUT_MS = 30000;
const MAX_COMMAND_OUTPUT_BYTES = 16384;
// Matches owo-ctl open_protocol::is_safe_token.
const SAFE_TOKEN_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const ALLOWED_SYNC_FLAGS = new Set(['--offline', '--dry-run']);

function logErr(context: string, error: unknown): void {
  const detail = error instanceof Error ? error.message : String(error);
  process.stderr.write(`owo-telemetry: ${context}: ${detail}\n`);
}

function safeShortString(value: unknown, maxBytes = MAX_SHORT_FIELD_BYTES): string | undefined {
  if (typeof value !== 'string') return undefined;
  const trimmed = value.trim();
  if (!trimmed || CONTROL_OR_BIDI_RE.test(trimmed)) return undefined;
  if (Buffer.byteLength(trimmed, 'utf8') > maxBytes) return undefined;
  return trimmed;
}

function safeResumeToken(value: unknown): string | undefined {
  const token = safeShortString(value, MAX_RESUME_TOKEN_BYTES);
  if (!token || token.includes('..') || !SAFE_TOKEN_RE.test(token)) return undefined;
  return token;
}

function nonNegInt(value: unknown): number | undefined {
  if (typeof value !== 'number' || !Number.isFinite(value) || value < 0) return undefined;
  const truncated = Math.trunc(value);
  return Number.isSafeInteger(truncated) ? truncated : undefined;
}

function nonNegFinite(value: unknown): number | undefined {
  if (typeof value !== 'number' || !Number.isFinite(value) || value < 0) return undefined;
  return value;
}

function saturatingAddInt(a: number, b: number): number {
  const sum = a + b;
  return sum > Number.MAX_SAFE_INTEGER ? Number.MAX_SAFE_INTEGER : sum;
}

function isSubagent(): boolean {
  return process.env.OWO_PI_SUBAGENT === '1';
}

function resolveOwoCliBin(): string | null {
  if (process.env.OWO_BIN !== undefined) {
    const explicit = process.env.OWO_BIN.trim();
    if (!explicit) return null;
    return isExecutableFile(explicit, logErr) ? explicit : null;
  }
  const owoHome = resolveOwoHome(process.env, logErr);
  if (owoHome) {
    for (const rel of ['global/releases/current/bin/owo', 'global/releases/current/owo']) {
      const candidate = path.join(owoHome, rel);
      if (isExecutableFile(candidate, logErr)) return candidate;
    }
  }
  const homeDir = safeHomedir(process.env, logErr);
  if (homeDir) {
    const localBin = path.join(homeDir, '.local', 'bin', 'owo');
    if (isExecutableFile(localBin, logErr)) return localBin;
  }
  return 'owo';
}

function activeOwoSessionId(): string | undefined {
  if (isSubagent()) return undefined;
  return safeShortString(process.env.OWO_SESSION_ID);
}

function readResumeId(ctx?: PiContext): string | undefined {
  const mgr = ctx?.sessionManager;
  if (!mgr || typeof mgr !== 'object') return undefined;
  if (typeof mgr.getSessionId === 'function') {
    try {
      return safeResumeToken(mgr.getSessionId());
    } catch (error) {
      logErr('getSessionId failed', error);
      return undefined;
    }
  }
  return safeResumeToken(mgr.sessionId);
}

async function runOwoSyncCommand(
  args: string[],
): Promise<{ code: number | null; output: string; error?: string }> {
  const res = await runBoundedCommand('bash', [owoSyncPath, ...args], {
    timeoutMs: COMMAND_TIMEOUT_MS,
    maxOutputBytes: MAX_COMMAND_OUTPUT_BYTES,
    detached: true,
    combineStreams: true,
    logErr,
  });
  if (res.timedOut) {
    return {
      code: null,
      output: res.combined.trim(),
      error: `owo-sync timed out after ${COMMAND_TIMEOUT_MS}ms`,
    };
  }
  if (res.error) {
    return {
      code: null,
      output: '',
      error: `failed to run owo-sync: ${res.error}`,
    };
  }
  return {
    code: res.code,
    output: res.combined.trim(),
  };
}

function formatCommandNotice(
  commandName: string,
  result: { code: number | null; output: string; error?: string },
): { level: 'info' | 'error'; message: string } {
  if (result.error) {
    return { level: 'error', message: `${commandName}: ${result.error}` };
  }
  const lines = result.output
    .split('\n')
    .map((line) => line.trim())
    .filter((line) => line.length > 0);
  const tail = lines.slice(-6).join('\n');
  if (result.code === 0) {
    return {
      level: 'info',
      message: tail ? `${commandName} succeeded:\n${tail}` : `${commandName} succeeded.`,
    };
  }
  const exitText = `exited with code ${result.code ?? 'null'}`;
  return {
    level: 'error',
    message: tail ? `${commandName} ${exitText}:\n${tail}` : `${commandName} ${exitText}.`,
  };
}

class SessionAccumulator {
  input = 0;
  output = 0;
  cacheRead = 0;
  cacheWrite = 0;
  costUsd = 0;
  hasTokens = false;
  hasCost = false;
  lastTurnContextTokens: number | undefined = undefined;
  private seenMessages = new WeakSet<object>();
  private seenKeys = new Set<string>();

  reset(): void {
    this.input = 0;
    this.output = 0;
    this.cacheRead = 0;
    this.cacheWrite = 0;
    this.costUsd = 0;
    this.hasTokens = false;
    this.hasCost = false;
    this.lastTurnContextTokens = undefined;
    this.seenMessages = new WeakSet<object>();
    this.seenKeys.clear();
  }

  private rememberKey(key: string): void {
    if (this.seenKeys.size >= MAX_SEEN_KEYS) {
      const oldest = this.seenKeys.values().next().value;
      if (oldest !== undefined) {
        this.seenKeys.delete(oldest);
      }
    }
    this.seenKeys.add(key);
  }

  recordMessage(rawMessage: unknown): boolean {
    if (!rawMessage || typeof rawMessage !== 'object' || Array.isArray(rawMessage)) {
      return false;
    }
    const msg = rawMessage as Record<string, unknown>;
    if (msg.role !== 'assistant') return false;
    if (this.seenMessages.has(msg)) return false;

    const rawUsage = msg.usage;
    if (!rawUsage || typeof rawUsage !== 'object' || Array.isArray(rawUsage)) {
      return false;
    }
    const usage = rawUsage as Record<string, unknown>;

    const msgId =
      typeof msg.id === 'string' && msg.id.trim().length > 0 ? `id:${msg.id.trim()}` : undefined;
    const ts =
      typeof msg.timestamp === 'number' && Number.isFinite(msg.timestamp)
        ? `ts:${msg.timestamp}`
        : typeof msg.timestamp === 'string' && msg.timestamp.trim().length > 0
          ? `ts:${msg.timestamp.trim()}`
          : undefined;
    const dedupKey = msgId ?? ts;
    if (dedupKey !== undefined && this.seenKeys.has(dedupKey)) {
      this.seenMessages.add(msg);
      return false;
    }

    const input = nonNegInt(usage.input);
    const output = nonNegInt(usage.output);
    const cacheRead = nonNegInt(usage.cacheRead ?? usage.cache_read);
    const cacheWrite = nonNegInt(usage.cacheWrite ?? usage.cache_write);
    const totalTokens = nonNegInt(usage.totalTokens ?? usage.total_tokens);

    let costDelta: number | undefined;
    if (typeof usage.cost === 'number') {
      costDelta = nonNegFinite(usage.cost);
    } else if (usage.cost && typeof usage.cost === 'object' && !Array.isArray(usage.cost)) {
      costDelta = nonNegFinite((usage.cost as Record<string, unknown>).total);
    }

    const hasAnyToken =
      input !== undefined ||
      output !== undefined ||
      cacheRead !== undefined ||
      cacheWrite !== undefined;
    if (!hasAnyToken && costDelta === undefined && totalTokens === undefined) {
      return false;
    }

    this.seenMessages.add(msg);
    if (dedupKey !== undefined) {
      this.rememberKey(dedupKey);
    }

    if (hasAnyToken) {
      this.input = saturatingAddInt(this.input, input ?? 0);
      this.output = saturatingAddInt(this.output, output ?? 0);
      this.cacheRead = saturatingAddInt(this.cacheRead, cacheRead ?? 0);
      this.cacheWrite = saturatingAddInt(this.cacheWrite, cacheWrite ?? 0);
      this.hasTokens = true;
    }

    const turnTokens =
      totalTokens !== undefined && totalTokens > 0
        ? totalTokens
        : hasAnyToken
          ? saturatingAddInt(
              saturatingAddInt(input ?? 0, output ?? 0),
              saturatingAddInt(cacheRead ?? 0, cacheWrite ?? 0),
            )
          : undefined;
    if (turnTokens !== undefined && turnTokens > 0) {
      this.lastTurnContextTokens = turnTokens;
    }

    if (costDelta !== undefined) {
      const nextCost = this.costUsd + costDelta;
      if (Number.isFinite(nextCost)) {
        this.costUsd = Number(nextCost.toFixed(8));
        this.hasCost = true;
      }
    }

    return true;
  }

  buildPayload(sessionId: string, ctx?: PiContext): TelemetryPayload {
    const payload: TelemetryPayload = {
      session_id: sessionId,
      agent: 'pi',
    };

    const provider = safeShortString(ctx?.model?.provider);
    if (provider) payload.provider = provider;

    const model = safeShortString(ctx?.model?.id) ?? safeShortString(ctx?.model?.name);
    if (model) payload.model = model;

    const resumeId = readResumeId(ctx);
    if (resumeId) payload.resume_id = resumeId;

    const tokens: TokenUsagePayload = {};
    if (this.hasTokens) {
      tokens.input = this.input;
      tokens.output = this.output;
      tokens.cache_read = this.cacheRead;
      tokens.cache_write = this.cacheWrite;
    }

    const rawModelWindow = nonNegInt(ctx?.model?.contextWindow);
    const modelWindow = rawModelWindow && rawModelWindow > 0 ? rawModelWindow : undefined;
    let contextUsed: number | undefined;
    let contextWindow: number | undefined;
    let ctxPct: number | undefined;
    let explicitUnknownUsage = false;

    if (typeof ctx?.getContextUsage === 'function') {
      try {
        const cu = ctx.getContextUsage();
        if (cu && typeof cu === 'object') {
          if (cu.tokens === null && cu.usedTokens === undefined && cu.percent === null) {
            explicitUnknownUsage = true;
          }
          contextUsed = nonNegInt(cu.tokens ?? cu.usedTokens);
          const cuWindow = nonNegInt(cu.contextWindow);
          contextWindow = cuWindow && cuWindow > 0 ? cuWindow : modelWindow;
          const rawPct = nonNegFinite(cu.percent);
          if (rawPct !== undefined) {
            ctxPct = Math.min(100, Math.round(rawPct));
          }
        }
      } catch (error) {
        logErr('getContextUsage failed', error);
      }
    }

    if (contextWindow === undefined) {
      contextWindow = modelWindow;
    }
    if (!explicitUnknownUsage && contextUsed === undefined && this.lastTurnContextTokens !== undefined) {
      contextUsed = this.lastTurnContextTokens;
    }
    if (
      !explicitUnknownUsage &&
      ctxPct === undefined &&
      contextUsed !== undefined &&
      contextWindow !== undefined &&
      contextWindow > 0
    ) {
      ctxPct = Math.min(100, Math.round((contextUsed / contextWindow) * 100));
    }

    if (contextUsed !== undefined) tokens.context_used = contextUsed;
    if (contextWindow !== undefined && contextWindow > 0) tokens.context_window = contextWindow;
    if (Object.keys(tokens).length > 0) {
      payload.tokens = tokens;
    }
    if (ctxPct !== undefined) {
      payload.ctx_pct = ctxPct;
    }
    if (this.hasCost) {
      payload.cost_usd = this.costUsd;
    }

    return payload;
  }
}

class TelemetryDispatcher {
  private inFlight: ChildProcess | null = null;
  private pendingJson: string | null = null;
  private lastEnqueuedJson: string | null = null;

  reset(): void {
    this.pendingJson = null;
    this.lastEnqueuedJson = null;
  }

  enqueue(payloadJson: string): void {
    if (payloadJson === this.lastEnqueuedJson) {
      return;
    }
    if (this.inFlight) {
      this.pendingJson = payloadJson;
      this.lastEnqueuedJson = payloadJson;
      return;
    }
    void this.dispatch(payloadJson, TELEMETRY_TIMEOUT_MS, false);
  }

  sendClear(payloadJson: string): Promise<void> {
    this.pendingJson = null;
    this.lastEnqueuedJson = null;
    if (this.inFlight) {
      const stale = this.inFlight;
      this.inFlight = null;
      terminateProcessGroup(stale, 'SIGKILL', { processGroup: false, logErr });
    }
    return this.dispatch(payloadJson, SHUTDOWN_TIMEOUT_MS, true);
  }

  private dispatch(payloadJson: string, timeoutMs: number, waitForExit: boolean): Promise<void> {
    const owoBin = resolveOwoCliBin();
    if (!owoBin) return Promise.resolve();

    let child: ChildProcess;
    try {
      child = spawn(owoBin, ['ptyd', 'session_telemetry', '--json', payloadJson], {
        stdio: ['ignore', 'ignore', 'ignore'],
      });
    } catch (error) {
      logErr('failed to spawn owo', error);
      return Promise.resolve();
    }

    if (typeof child.pid !== 'number' || child.pid <= 0) {
      child.on('error', (error: NodeJS.ErrnoException) => {
        if (error && error.code !== 'ENOENT') {
          logErr('owo spawn error', error);
        }
      });
      return Promise.resolve();
    }

    this.inFlight = child;
    if (!waitForExit) {
      this.lastEnqueuedJson = payloadJson;
      child.unref();
    }

    return new Promise((resolve) => {
      let settled = false;
      const finish = (failed: boolean): void => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (failed && this.lastEnqueuedJson === payloadJson) {
          this.lastEnqueuedJson = null;
        }
        if (this.inFlight === child) {
          this.inFlight = null;
        }
        if (this.pendingJson !== null && this.inFlight === null) {
          const next = this.pendingJson;
          this.pendingJson = null;
          void this.dispatch(next, TELEMETRY_TIMEOUT_MS, false);
        }
        resolve();
      };

      const timer = setTimeout(() => {
        terminateProcessGroup(child, 'SIGKILL', { processGroup: false, logErr });
        finish(true);
      }, timeoutMs);
      if (!waitForExit) {
        timer.unref();
      }

      child.on('error', (error: NodeJS.ErrnoException) => {
        if (error && error.code !== 'ENOENT') {
          logErr('owo spawn error', error);
        }
        finish(true);
      });

      child.on('close', (code) => {
        finish(code !== 0);
      });
    });
  }
}

export default function owoTelemetryExtension(pi: PiExtensionAPI): void {
  const accumulator = new SessionAccumulator();
  const dispatcher = new TelemetryDispatcher();

  const emitSnapshot = (ctx?: PiContext): void => {
    const sessionId = activeOwoSessionId();
    if (!sessionId) return;
    const payload = accumulator.buildPayload(sessionId, ctx);
    dispatcher.enqueue(JSON.stringify(payload));
  };

  if (typeof pi.registerCommand === 'function') {
    pi.registerCommand('owo-doctor', {
      description: 'Run OwO Harness read-only diagnostics (owo-sync --doctor)',
      handler: async (_args, ctx) => {
        const result = await runOwoSyncCommand(['--doctor']);
        const notice = formatCommandNotice('/owo-doctor', result);
        ctx?.ui?.notify?.(notice.message, notice.level);
      },
    });

    pi.registerCommand('owo-sync', {
      description: 'Run OwO Harness sync (supports optional --offline and --dry-run)',
      handler: async (rawArgs, ctx) => {
        const tokens =
          typeof rawArgs === 'string'
            ? rawArgs
                .trim()
                .split(/\s+/)
                .filter((tok) => tok.length > 0)
            : [];
        const invalid = tokens.filter((tok) => !ALLOWED_SYNC_FLAGS.has(tok));
        if (invalid.length > 0) {
          ctx?.ui?.notify?.(
            `/owo-sync: unsupported option(s): ${invalid.join(' ')} (allowed: --offline, --dry-run)`,
            'warning',
          );
          return;
        }
        const result = await runOwoSyncCommand(tokens);
        const notice = formatCommandNotice('/owo-sync', result);
        ctx?.ui?.notify?.(notice.message, notice.level);
      },
    });
  }

  pi.on('session_start', (_event, ctx) => {
    accumulator.reset();
    dispatcher.reset();
    if (!isSubagent()) {
      ctx?.ui?.setStatus?.('owo', 'owo-guard');
    }
    emitSnapshot(ctx);
  });

  pi.on('turn_start', (_event, ctx) => {
    emitSnapshot(ctx);
  });

  pi.on('message_end', (event, ctx) => {
    if (accumulator.recordMessage(event?.message)) {
      emitSnapshot(ctx);
    }
  });

  pi.on('turn_end', (event, ctx) => {
    accumulator.recordMessage(event?.message);
    emitSnapshot(ctx);
  });

  pi.on('model_select', (_event, ctx) => {
    emitSnapshot(ctx);
  });

  pi.on('session_shutdown', () => {
    accumulator.reset();
    const sessionId = activeOwoSessionId();
    if (!sessionId) {
      dispatcher.reset();
      return;
    }
    return dispatcher.sendClear(JSON.stringify({ session_id: sessionId, clear: true }));
  });
}
