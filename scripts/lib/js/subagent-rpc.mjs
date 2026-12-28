// Pi RPC session transport adapter: verified guard & helper loading (INV-1), recursion caps (INV-2),
// active-process tracking, strict 0x0A JSONL framing, and bounded abort -> SIGTERM -> SIGKILL
// process-group teardown (INV-6).

import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import {
  appendBounded,
  createStderrLogger,
  destroyChildStreams,
  isErrnoCode,
  terminateProcessGroup,
} from './runtime-helpers.mjs';
import {
  DEFAULT_ABORT_GRACE_MS,
  DEFAULT_SETTLE_GRACE_MS,
  DEFAULT_TERM_GRACE_MS,
  DEFAULT_WORKER_TIMEOUT_MS,
  LfJsonlDecoder,
  MAX_CAPTURED_MESSAGES,
  MAX_HELPER_OUTPUT_BYTES,
  MAX_PROTOCOL_ERRORS,
  MAX_RPC_LINE_BYTES,
  MAX_SUBAGENT_DEPTH,
  SubagentError,
  extractMessageText,
  validateModelName,
  validatePositiveMs,
} from './subagent-core.mjs';

/** Byte length of random hex suffixes appended to outbound RPC prompt/abort request IDs. */
const RANDOM_ID_BYTES = 4;

/** Shared guard helper modules imported by `.pi/extensions/owo-guard.ts` verified as regular non-symlinks (INV-1). */
const GUARD_HELPER_FILES = Object.freeze(['guard-bridge.mjs', 'runtime-helpers.mjs']);
/** Shared helper modules imported by `.pi/extensions/owo-subagent.ts` verified as regular non-symlinks (INV-1). */
const SUBAGENT_HELPER_FILES = Object.freeze([
  'runtime-helpers.mjs',
  'subagent-core.mjs',
  'subagent-rpc.mjs',
  'subagent-worktree.mjs',
  'subagent-tracker.mjs',
]);

const logSubagentErr = createStderrLogger('owo-subagent');

/** Tracks active Pi RPC child sessions so parent `session_shutdown` or `AbortSignal` drains every worker cleanly. */
export class ActiveProcessRegistry {
  constructor() {
    this.entries = new Set();
  }

  /** Registers an abort handle and returns an idempotent unregister callback. */
  register(entry) {
    this.entries.add(entry);
    return () => {
      this.entries.delete(entry);
    };
  }

  /** Aborts every active child concurrently and waits for all exit promises to settle. */
  async shutdownAll() {
    const active = [...this.entries];
    await Promise.allSettled(active.map((entry) => entry.abort()));
  }
}

/** Verifies `extPath` exists as a regular non-symlink file via `lstatSync` (fail-closed `GUARD_UNAVAILABLE`). */
export function verifyRegularExtensionFile(extPath, label) {
  const resolved = path.resolve(extPath);
  let stats;
  try {
    stats = fs.lstatSync(resolved);
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    throw new SubagentError(
      'GUARD_UNAVAILABLE',
      `required ${label} extension unavailable at ${resolved}: ${detail}`,
      { cause: error },
    );
  }
  if (stats.isSymbolicLink()) {
    throw new SubagentError(
      'GUARD_UNAVAILABLE',
      `refusing symlinked ${label} extension at ${resolved} (fail-closed)`,
    );
  }
  if (!stats.isFile()) {
    throw new SubagentError(
      'GUARD_UNAVAILABLE',
      `${label} path is not a regular file: ${resolved} (fail-closed)`,
    );
  }
  return resolved;
}

/** Verifies `.pi/extensions/owo-guard.ts` and its shared `scripts/lib/js/` guard modules are regular non-symlinks. */
export function verifyGuardExtensionBundle(guardExtensionPath) {
  const verifiedGuard = verifyRegularExtensionFile(guardExtensionPath, 'owo-guard.ts');
  const jsLibDir = path.resolve(path.dirname(verifiedGuard), '../../scripts/lib/js');
  for (const helperFile of GUARD_HELPER_FILES) {
    verifyRegularExtensionFile(path.join(jsLibDir, helperFile), helperFile);
  }
  return verifiedGuard;
}

/** Verifies `.pi/extensions/owo-subagent.ts` and its shared `scripts/lib/js/` helper modules are regular non-symlinks. */
export function verifySubagentExtensionBundle(subagentExtensionPath) {
  const verifiedSubagent = verifyRegularExtensionFile(subagentExtensionPath, 'owo-subagent.ts');
  const jsLibDir = path.resolve(path.dirname(verifiedSubagent), '../../scripts/lib/js');
  for (const helperFile of SUBAGENT_HELPER_FILES) {
    verifyRegularExtensionFile(path.join(jsLibDir, helperFile), helperFile);
  }
  return verifiedSubagent;
}

/** Parses `OWO_PI_SUBAGENT_DEPTH` (or `OWO_PI_SUBAGENT=1` fallback) into the current nesting depth (`0`, `1`, `2`). */
export function resolveCurrentDepth(env) {
  const raw = env.OWO_PI_SUBAGENT_DEPTH;
  if (raw !== undefined && /^\d+$/.test(raw.trim())) {
    return Number(raw.trim());
  }
  return env.OWO_PI_SUBAGENT === '1' ? 1 : 0;
}

/** Serializes one JSON command + `0x0A` LF frame onto `child.stdin`, returning false if unwritable or write throws. */
function writeRpcLine(child, payload, logErr = logSubagentErr) {
  if (!child.stdin || child.stdin.destroyed || !child.stdin.writable) {
    return false;
  }
  const encoded = `${JSON.stringify(payload)}\n`;
  try {
    child.stdin.write(Buffer.from(encoded, 'utf8'));
    return true;
  } catch (error) {
    logErr('failed to write RPC command', error);
    return false;
  }
}

/**
 * Spawns one isolated `pi --mode rpc --no-session --no-extensions` child with verified `owo-guard.ts`,
 * forced subagent env (`OWO_PI_SUBAGENT=1`, `OWO_ACTOR_TYPE=agent`, `OWO_SESSION_ID` deleted),
 * strict `0x0A` JSONL decoding, and bounded `abort` -> `SIGTERM` -> `SIGKILL` process-group teardown.
 */
export async function runPiRpcSession(options, runtime) {
  const startedAt = Date.now();
  const nextDepth = options.depth ?? runtime.currentDepth + 1;
  if (nextDepth > MAX_SUBAGENT_DEPTH) {
    throw new SubagentError(
      'RECURSION_BLOCKED',
      `refusing nested Pi subagent at depth ${nextDepth} (max ${MAX_SUBAGENT_DEPTH})`,
    );
  }

  const verifiedGuard = verifyGuardExtensionBundle(runtime.guardExtensionPath);
  const verifiedSubagent =
    nextDepth < MAX_SUBAGENT_DEPTH
      ? verifySubagentExtensionBundle(runtime.subagentExtensionPath)
      : null;

  const model = validateModelName(options.model);
  const timeoutMs = validatePositiveMs(options.timeoutMs, DEFAULT_WORKER_TIMEOUT_MS, 'timeoutMs');
  const abortGraceMs = validatePositiveMs(options.abortGraceMs, DEFAULT_ABORT_GRACE_MS, 'abortGraceMs');
  const termGraceMs = validatePositiveMs(options.termGraceMs, DEFAULT_TERM_GRACE_MS, 'termGraceMs');
  const settleGraceMs = validatePositiveMs(options.settleGraceMs, DEFAULT_SETTLE_GRACE_MS, 'settleGraceMs');

  // --no-extensions prevents duplicate owo-guard.ts loading and blocks untrusted worktree extensions.
  const args = [
    '--mode',
    'rpc',
    '--no-session',
    '--no-extensions',
    '--thinking',
    options.thinking,
    '--extension',
    verifiedGuard,
  ];
  if (verifiedSubagent) {
    args.push('--extension', verifiedSubagent);
  }
  if (model) {
    args.push('--model', model);
  }

  // Force subagent invariants last and strip driver OWO_SESSION_ID so workers cannot collide with driver session/claims.
  const childEnv = {
    ...runtime.env,
    ...(options.extraEnv ?? {}),
    OWO_PI_SUBAGENT: '1',
    OWO_PI_SUBAGENT_DEPTH: String(nextDepth),
    OWO_ACTOR_TYPE: 'agent',
  };
  delete childEnv.OWO_SESSION_ID;

  if (options.signal?.aborted) {
    return {
      ok: false,
      status: 'aborted',
      errorCode: 'WORKER_ABORTED',
      finalText: '',
      messages: [],
      eventsCount: 0,
      protocolErrors: [],
      stderr: '',
      exitCode: null,
      signal: null,
      escalatedSignal: null,
      abortSent: false,
      durationMs: Date.now() - startedAt,
      error: 'aborted before spawn',
    };
  }

  return new Promise((resolve) => {
    let settled = false;
    let completionMarked = false;
    let abortReason = null;
    let abortSent = false;
    let escalatedSignal = null;
    let rpcError;
    let eventsCount = 0;
    let finalText = '';
    const messages = [];
    const protocolErrors = [];
    const stderrChunks = [];
    let stderrBytes = 0;

    let wallTimer = null;
    let settleTimer = null;
    let abortGraceTimer = null;
    let termGraceTimer = null;

    const decoder = new LfJsonlDecoder(MAX_RPC_LINE_BYTES);
    const promptReqId = `prompt-${crypto.randomBytes(RANDOM_ID_BYTES).toString('hex')}`;

    const clearEscalationTimers = () => {
      if (abortGraceTimer) clearTimeout(abortGraceTimer);
      if (termGraceTimer) clearTimeout(termGraceTimer);
      abortGraceTimer = null;
      termGraceTimer = null;
    };

    const clearAllTimers = () => {
      if (wallTimer) clearTimeout(wallTimer);
      if (settleTimer) clearTimeout(settleTimer);
      wallTimer = null;
      settleTimer = null;
      clearEscalationTimers();
    };

    let child;
    try {
      child = spawn(runtime.piBin, args, {
        cwd: options.cwd,
        env: childEnv,
        stdio: ['pipe', 'pipe', 'pipe'],
        detached: true,
      });
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      resolve({
        ok: false,
        status: 'failed',
        errorCode: 'WORKER_EXITED_EARLY',
        finalText: '',
        messages: [],
        eventsCount: 0,
        protocolErrors: [],
        stderr: '',
        exitCode: null,
        signal: null,
        escalatedSignal: null,
        abortSent: false,
        durationMs: Date.now() - startedAt,
        error: `failed to spawn ${runtime.piBin}: ${detail}`,
      });
      return;
    }

    const armEscalationTimers = () => {
      clearEscalationTimers();
      abortGraceTimer = setTimeout(() => {
        if (settled) return;
        escalatedSignal = 'SIGTERM';
        terminateProcessGroup(child, 'SIGTERM', { processGroup: true, logErr: logSubagentErr });

        termGraceTimer = setTimeout(() => {
          if (settled) return;
          escalatedSignal = 'SIGKILL';
          terminateProcessGroup(child, 'SIGKILL', { processGroup: true, logErr: logSubagentErr });
          destroyChildStreams(child);
        }, termGraceMs);
      }, abortGraceMs);
    };

    const initiateAbort = (reason) => {
      if (settled || abortReason !== null) return;
      abortReason = reason;
      if (settleTimer) {
        clearTimeout(settleTimer);
        settleTimer = null;
      }
      const abortReqId = `abort-${crypto.randomBytes(RANDOM_ID_BYTES).toString('hex')}`;
      abortSent = writeRpcLine(child, { id: abortReqId, type: 'abort' });
      armEscalationTimers();
    };

    const markCompleteAndClose = (flushing) => {
      if (settled || completionMarked || abortReason !== null) return;
      completionMarked = true;
      if (settleTimer) {
        clearTimeout(settleTimer);
        settleTimer = null;
      }
      if (flushing) return;
      try {
        child.stdin?.end();
      } catch (error) {
        logSubagentErr('failed to close RPC stdin on completion', error);
      }
      // Guard against a child that ignores EOF on stdin after settling.
      armEscalationTimers();
    };

    const onExternalAbort = () => {
      initiateAbort('aborted');
    };
    options.signal?.addEventListener('abort', onExternalAbort, { once: true });

    let exitResolve = null;
    const exitedPromise = new Promise((res) => {
      exitResolve = res;
    });
    const unregisterProcess = runtime.processes.register({
      abort: async () => {
        initiateAbort('aborted');
        await exitedPromise;
      },
    });

    const handleDecodedItem = (item, flushing) => {
      if (!item.ok) {
        if (protocolErrors.length < MAX_PROTOCOL_ERRORS) {
          protocolErrors.push(item.error);
        }
        return;
      }
      const ev = item.value;
      eventsCount += 1;
      if (options.onEvent) {
        try {
          options.onEvent(ev);
        } catch (error) {
          logSubagentErr('onEvent callback threw', error);
        }
      }

      const evType = typeof ev.type === 'string' ? ev.type : '';

      if (evType === 'response' && ev.id === promptReqId && ev.success === false) {
        rpcError = typeof ev.error === 'string' ? ev.error : 'prompt RPC command failed';
        if (!flushing) initiateAbort('aborted');
        return;
      }

      if (evType === 'extension_ui_request' && typeof ev.id === 'string') {
        // Headless RPC worker has no human TUI; cancel UI requests immediately to prevent deadlock.
        if (!flushing) {
          writeRpcLine(child, { type: 'extension_ui_response', id: ev.id, cancelled: true });
        }
        return;
      }

      if (evType === 'message_end' && ev.message && typeof ev.message === 'object') {
        const msg = ev.message;
        if (messages.length < MAX_CAPTURED_MESSAGES) {
          messages.push(msg);
        }
        if (msg.role === 'assistant') {
          const text = extractMessageText(msg);
          if (text) finalText = text;
        }
        return;
      }

      if (
        evType === 'agent_start' ||
        evType === 'turn_start' ||
        evType === 'auto_retry_start' ||
        evType === 'auto_compaction_start'
      ) {
        if (settleTimer) {
          clearTimeout(settleTimer);
          settleTimer = null;
        }
        return;
      }

      if (evType === 'agent_settled') {
        if (abortReason !== null) {
          if (!flushing) {
            try {
              child.stdin?.end();
            } catch (error) {
              logSubagentErr('failed to close stdin after abort settle', error);
            }
          }
          return;
        }
        markCompleteAndClose(flushing);
        return;
      }

      if (evType === 'agent_end') {
        if (Array.isArray(ev.messages)) {
          for (const msg of ev.messages) {
            if (msg && typeof msg === 'object' && msg.role === 'assistant') {
              const text = extractMessageText(msg);
              if (text) finalText = text;
            }
          }
        }
        if (abortReason !== null) {
          if (!flushing) {
            try {
              child.stdin?.end();
            } catch (error) {
              logSubagentErr('failed to close stdin after abort agent_end', error);
            }
          }
          return;
        }
        const willContinue =
          ev.willContinue === true ||
          ev.autoRetry === true ||
          ev.compacting === true ||
          ev.settled === false;
        if (!willContinue) {
          if (flushing) {
            markCompleteAndClose(true);
          } else if (!settleTimer) {
            settleTimer = setTimeout(() => {
              settleTimer = null;
              markCompleteAndClose(false);
            }, settleGraceMs);
          }
        }
      }
    };

    const finalize = (code, signal, spawnErr) => {
      if (settled) return;
      // Flush any trailing unterminated frame before marking settled so completion events are not dropped.
      for (const item of decoder.flush()) {
        handleDecodedItem(item, true);
      }
      settled = true;
      clearAllTimers();
      options.signal?.removeEventListener('abort', onExternalAbort);
      unregisterProcess();
      exitResolve?.();

      const stderrText = Buffer.concat(stderrChunks).toString('utf8').trim();
      const durationMs = Date.now() - startedAt;

      let ok = false;
      let status = 'failed';
      let errorCode;
      let error;

      if (spawnErr) {
        errorCode = 'WORKER_EXITED_EARLY';
        error = spawnErr;
      } else if (rpcError) {
        // Evaluate rpcError before abortReason so RPC command failures are not masked by abort teardown.
        errorCode = 'RPC_COMMAND_FAILED';
        error = rpcError;
      } else if (protocolErrors.length > 0) {
        errorCode = 'RPC_PROTOCOL_ERROR';
        error = protocolErrors[0];
      } else if (abortReason === 'timed_out') {
        status = 'timed_out';
        errorCode = 'WORKER_TIMED_OUT';
        error = `Pi RPC worker timed out after ${timeoutMs}ms`;
      } else if (abortReason === 'aborted') {
        status = 'aborted';
        errorCode = 'WORKER_ABORTED';
        error = 'Pi RPC worker aborted';
      } else if (completionMarked && code === 0) {
        ok = true;
        status = 'completed';
      } else {
        errorCode = 'WORKER_EXITED_EARLY';
        error = !completionMarked
          ? `Pi RPC worker exited before agent_settled/agent_end (code=${code ?? 'null'}, signal=${signal ?? 'none'})`
          : `Pi RPC worker exited with code ${code ?? 'null'}`;
      }

      resolve({
        ok,
        status,
        errorCode,
        finalText,
        messages,
        eventsCount,
        protocolErrors,
        stderr: stderrText,
        exitCode: code,
        signal,
        escalatedSignal,
        abortSent,
        durationMs,
        error,
      });
    };

    wallTimer = setTimeout(() => {
      initiateAbort('timed_out');
    }, timeoutMs);

    child.stdout?.on('data', (chunk) => {
      for (const item of decoder.push(chunk)) {
        handleDecodedItem(item, false);
      }
    });

    child.stderr?.on('data', (chunk) => {
      stderrBytes = appendBounded(stderrChunks, stderrBytes, chunk, MAX_HELPER_OUTPUT_BYTES);
    });

    child.stdin?.on('error', (error) => {
      if (isErrnoCode(error, 'EPIPE')) return;
      rpcError = `Pi RPC stdin error: ${error.message}`;
    });

    child.on('error', (error) => {
      finalize(null, null, `failed to spawn ${runtime.piBin}: ${error.message}`);
    });

    child.on('close', (code, signal) => {
      finalize(code, signal);
    });

    const sent = writeRpcLine(child, {
      id: promptReqId,
      type: 'prompt',
      message: options.prompt,
    });
    if (!sent) {
      rpcError = 'failed to write initial prompt command to Pi RPC stdin';
      initiateAbort('aborted');
    }
  });
}
