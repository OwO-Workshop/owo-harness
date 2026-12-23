// OwO Harness Pi telemetry and command extension (zero npm dependencies, Node built-ins only).
// Sets the OwO footer status badge, registers /owo-doctor and /owo-sync commands, and bridges
// Pi session telemetry into `owo ptyd session_telemetry` when OWO_SESSION_ID is set.
// Emits zero terminal escape sequences and never modifies cached plan-usage files.

import { spawn } from 'node:child_process';
import type { ChildProcess } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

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
  cwd?: unknown;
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
const TELEMETRY_TIMEOUT_MS = 3000;
const SHUTDOWN_TIMEOUT_MS = 2000;
const COMMAND_TIMEOUT_MS = 30000;
const MAX_COMMAND_OUTPUT_BYTES = 16384;
const SAFE_TOKEN_RE = /^[A-Za-z0-9._:@/-]+$/;
const ALLOWED_SYNC_FLAGS = new Set(['--offline', '--dry-run']);

function hasControlOrBidi(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (
      code <= 0x1f ||
      (code >= 0x7f && code <= 0x9f) ||
      code === 0x061c ||
      code === 0x200e ||
      code === 0x200f ||
      (code >= 0x202a && code <= 0x202e) ||
      (code >= 0x2066 && code <= 0x2069)
    ) {
      return true;
    }
  }
  return false;
}

function safeShortString(value: unknown, maxBytes = MAX_SHORT_FIELD_BYTES): string | undefined {
  if (typeof value !== 'string') return undefined;
  const trimmed = value.trim();
  if (!trimmed || hasControlOrBidi(trimmed)) return undefined;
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
  return Math.trunc(value);
}

function nonNegFinite(value: unknown): number | undefined {
  if (typeof value !== 'number' || !Number.isFinite(value) || value < 0) return undefined;
  return value === 0 ? 0 : value;
}

function stripTrailingSlashes(candidate: string): string {
  let result = candidate;
  while (result.length > 1 && result.endsWith('/')) {
    result = result.slice(0, -1);
  }
  return result;
}

function safeHomedir(): string {
  if (process.env.HOME && process.env.HOME.length > 0) {
    return process.env.HOME;
  }
  try {
    return os.homedir();
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    process.stderr.write(`owo-telemetry: failed to resolve home directory: ${detail}\n`);
    return '';
  }
}

function pathExists(targetPath: string): boolean {
  try {
    fs.lstatSync(targetPath);
    return true;
  } catch (error) {
    if (error && typeof error === 'object' && 'code' in error && error.code === 'ENOENT') {
      return false;
    }
    const detail = error instanceof Error ? error.message : String(error);
    process.stderr.write(`owo-telemetry: failed to stat ${targetPath}: ${detail}\n`);
    return false;
  }
}

function isExecutableFile(targetPath: string): boolean {
  try {
    if (!fs.statSync(targetPath).isFile()) return false;
    fs.accessSync(targetPath, fs.constants.X_OK);
    return true;
  } catch (error) {
    if (
      error &&
      typeof error === 'object' &&
      'code' in error &&
      (error.code === 'ENOENT' || error.code === 'EACCES' || error.code === 'ENOTDIR')
    ) {
      return false;
    }
    const detail = error instanceof Error ? error.message : String(error);
    process.stderr.write(`owo-telemetry: failed to check executable ${targetPath}: ${detail}\n`);
    return false;
  }
}

function resolveOwoHome(): string | null {
  if (process.env.OWO_HOME && process.env.OWO_HOME.length > 0) {
    return stripTrailingSlashes(process.env.OWO_HOME);
  }
  const homeDir = safeHomedir();
  if (!homeDir) return null;
  const dotOwo = path.join(homeDir, '.owo');
  if (pathExists(dotOwo)) return dotOwo;
  const legacyContext = path.join(homeDir, 'context');
  if (pathExists(legacyContext)) return legacyContext;
  return dotOwo;
}

function resolveOwoCliBin(): string | null {
  if (process.env.OWO_BIN !== undefined) {
    const explicit = process.env.OWO_BIN.trim();
    if (!explicit) return null;
    return isExecutableFile(explicit) ? explicit : null;
  }
  const owoHome = resolveOwoHome();
  if (owoHome) {
    for (const rel of ['global/releases/current/bin/owo', 'global/releases/current/owo']) {
      const candidate = path.join(owoHome, rel);
      if (isExecutableFile(candidate)) return candidate;
    }
  }
  const homeDir = safeHomedir();
  if (homeDir) {
    const localBin = path.join(homeDir, '.local', 'bin', 'owo');
    if (isExecutableFile(localBin)) return localBin;
  }
  return 'owo';
}

function activeOwoSessionId(): string | undefined {
  return safeShortString(process.env.OWO_SESSION_ID);
}

function readResumeId(ctx?: PiContext): string | undefined {
  const mgr = ctx?.sessionManager;
  if (!mgr || typeof mgr !== 'object') return undefined;
  if (typeof mgr.getSessionId === 'function') {
    try {
      return safeResumeToken(mgr.getSessionId());
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      process.stderr.write(`owo-telemetry: getSessionId failed: ${detail}\n`);
      return undefined;
    }
  }
  return safeResumeToken(mgr.sessionId);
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

function runOwoSyncCommand(
  args: string[],
): Promise<{ code: number | null; output: string; error?: string }> {
  return new Promise((resolve) => {
    let settled = false;
    let totalBytes = 0;
    const chunks: Buffer[] = [];

    const finish = (result: { code: number | null; output: string; error?: string }): void => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve(result);
    };

    const child = spawn('bash', [owoSyncPath, ...args], {
      stdio: ['ignore', 'pipe', 'pipe'],
      detached: true,
    });

    const timer = setTimeout(() => {
      terminateChild(child);
      finish({
        code: null,
        output: Buffer.concat(chunks).toString('utf8').trim(),
        error: `owo-sync timed out after ${COMMAND_TIMEOUT_MS}ms`,
      });
    }, COMMAND_TIMEOUT_MS);

    const onChunk = (chunk: Buffer): void => {
      if (totalBytes >= MAX_COMMAND_OUTPUT_BYTES) return;
      const remaining = MAX_COMMAND_OUTPUT_BYTES - totalBytes;
      const slice = chunk.length > remaining ? chunk.subarray(0, remaining) : chunk;
      chunks.push(slice);
      totalBytes += slice.length;
    };

    child.stdout.on('data', onChunk);
    child.stderr.on('data', onChunk);

    child.on('error', (error: Error) => {
      finish({
        code: null,
        output: '',
        error: `failed to run owo-sync: ${error.message}`,
      });
    });

    child.on('close', (code) => {
      finish({
        code,
        output: Buffer.concat(chunks).toString('utf8').trim(),
      });
    });
  });
}

function formatCommandNotice(commandName: string, result: { code: number | null; output: string; error?: string }): {
  level: 'info' | 'error';
  message: string;
} {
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

    const ts =
      typeof msg.timestamp === 'number' || typeof msg.timestamp === 'string'
        ? String(msg.timestamp)
        : undefined;
    const msgId = typeof msg.id === 'string' && msg.id.length > 0 ? msg.id : undefined;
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
      this.seenKeys.add(dedupKey);
    }

    if (hasAnyToken) {
      this.input += input ?? 0;
      this.output += output ?? 0;
      this.cacheRead += cacheRead ?? 0;
      this.cacheWrite += cacheWrite ?? 0;
      this.hasTokens = true;
    }

    const turnTokens =
      totalTokens !== undefined && totalTokens > 0
        ? totalTokens
        : hasAnyToken
          ? (input ?? 0) + (output ?? 0) + (cacheRead ?? 0) + (cacheWrite ?? 0)
          : undefined;
    if (turnTokens !== undefined && turnTokens > 0) {
      this.lastTurnContextTokens = turnTokens;
    }

    if (costDelta !== undefined) {
      this.costUsd = Number((this.costUsd + costDelta).toFixed(8));
      this.hasCost = true;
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

    const modelWindow = nonNegInt(ctx?.model?.contextWindow);
    let contextUsed: number | undefined;
    let contextWindow: number | undefined;
    let ctxPct: number | undefined;

    if (typeof ctx?.getContextUsage === 'function') {
      try {
        const cu = ctx.getContextUsage();
        if (cu && typeof cu === 'object') {
          contextUsed = nonNegInt(cu.tokens ?? cu.usedTokens);
          contextWindow = nonNegInt(cu.contextWindow) ?? modelWindow;
          const rawPct = nonNegFinite(cu.percent);
          if (rawPct !== undefined) {
            ctxPct = Math.min(100, Math.round(rawPct));
          } else if (
            contextUsed !== undefined &&
            contextWindow !== undefined &&
            contextWindow > 0
          ) {
            ctxPct = Math.min(100, Math.round((contextUsed / contextWindow) * 100));
          }
        }
      } catch (error) {
        const detail = error instanceof Error ? error.message : String(error);
        process.stderr.write(`owo-telemetry: getContextUsage failed: ${detail}\n`);
      }
    } else if (modelWindow !== undefined && modelWindow > 0 && this.lastTurnContextTokens !== undefined) {
      contextUsed = this.lastTurnContextTokens;
      contextWindow = modelWindow;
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
      payload.cost_usd = this.costUsd === 0 ? 0 : this.costUsd;
    }

    return payload;
  }
}

function safeKillChild(child: ChildProcess): void {
  // Guard pid > 0: calling kill() on an ENOENT ChildProcess (pid 0) signals the whole process group.
  if (
    typeof child.pid === 'number' &&
    child.pid > 0 &&
    !child.killed &&
    child.exitCode === null &&
    child.signalCode === null
  ) {
    try {
      child.kill('SIGKILL');
    } catch (error) {
      if (!error || typeof error !== 'object' || !('code' in error) || error.code !== 'ESRCH') {
        const detail = error instanceof Error ? error.message : String(error);
        process.stderr.write(`owo-telemetry: failed to kill owo child: ${detail}\n`);
      }
    }
  }
}

class TelemetryDispatcher {
  private inFlight: ChildProcess | null = null;
  private pendingJson: string | null = null;
  private lastEnqueuedJson: string | null = null;

  enqueue(payloadJson: string): void {
    if (payloadJson === this.lastEnqueuedJson) {
      return;
    }
    this.lastEnqueuedJson = payloadJson;
    if (this.inFlight) {
      this.pendingJson = payloadJson;
      return;
    }
    this.dispatch(payloadJson, TELEMETRY_TIMEOUT_MS);
  }

  sendClear(payloadJson: string): void {
    this.pendingJson = null;
    this.lastEnqueuedJson = null;
    if (this.inFlight) {
      const stale = this.inFlight;
      this.inFlight = null;
      safeKillChild(stale);
    }
    this.dispatch(payloadJson, SHUTDOWN_TIMEOUT_MS);
  }

  private dispatch(payloadJson: string, timeoutMs: number): void {
    const owoBin = resolveOwoCliBin();
    if (!owoBin) return;

    let child: ChildProcess;
    try {
      child = spawn(owoBin, ['ptyd', 'session_telemetry', '--json', payloadJson], {
        stdio: ['ignore', 'ignore', 'ignore'],
      });
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      process.stderr.write(`owo-telemetry: failed to spawn owo: ${detail}\n`);
      return;
    }

    if (typeof child.pid !== 'number' || child.pid <= 0) {
      child.on('error', (error: NodeJS.ErrnoException) => {
        if (error && error.code !== 'ENOENT') {
          process.stderr.write(`owo-telemetry: owo spawn error: ${error.message}\n`);
        }
      });
      return;
    }

    this.inFlight = child;
    child.unref();

    let settled = false;
    const finish = (): void => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (this.inFlight === child) {
        this.inFlight = null;
      }
      if (this.pendingJson !== null && this.inFlight === null) {
        const next = this.pendingJson;
        this.pendingJson = null;
        this.dispatch(next, TELEMETRY_TIMEOUT_MS);
      }
    };

    const timer = setTimeout(() => {
      safeKillChild(child);
      finish();
    }, timeoutMs);
    timer.unref();

    child.on('error', (error: NodeJS.ErrnoException) => {
      if (error && error.code !== 'ENOENT') {
        process.stderr.write(`owo-telemetry: owo spawn error: ${error.message}\n`);
      }
      finish();
    });

    child.on('close', () => {
      finish();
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
    ctx?.ui?.setStatus?.('owo', 'owo-guard');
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
    if (!sessionId) return;
    dispatcher.sendClear(JSON.stringify({ session_id: sessionId, clear: true }));
  });
}
