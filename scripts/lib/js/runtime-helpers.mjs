// Shared zero-dependency runtime helpers for OwO Harness JS/TS adapters (Pi & OpenCode).
// Uses Node built-ins only; consolidates stderr logging, HOME/OWO_HOME resolution, path checks,
// safe process-group teardown (pid > 0, grandchild cleanup, clean ESRCH handling), and bounded command execution.

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

/** Matches ASCII/C1 control characters and Unicode bidi/line-separator controls rejected in identifiers and paths. */
export const CONTROL_OR_BIDI_RE = /[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]/;

/** Default wall-clock timeout (ms) for bounded helper commands when caller omits timeoutMs. */
const DEFAULT_BOUNDED_TIMEOUT_MS = 30_000;

/** Post-SIGKILL wait (ms) allowing kernel waitpid/close to settle before resolving on stuck pipe holders. */
const REAP_FALLBACK_MS = 250;

/** Max wait (ms) after SIGKILL for a detached process group, including grandchildren, to disappear. */
const GROUP_REAP_WAIT_MS = 2000;

/** Returns a `<prefix>: <context>: <detail>` stderr logger so adapters never duplicate error formatting. */
export function createStderrLogger(prefix) {
  return (context, error) => {
    const detail = error instanceof Error ? error.message : String(error);
    process.stderr.write(`${prefix}: ${context}: ${detail}\n`);
  };
}

const defaultLogErr = createStderrLogger('owo-runtime');

/** Removes redundant trailing `/` characters from a path while preserving filesystem root `/`. */
export function stripTrailingSlashes(candidate) {
  let result = candidate;
  while (result.length > 1 && result.endsWith('/')) {
    result = result.slice(0, -1);
  }
  return result;
}

/** Returns true when `error` is a non-null object carrying errno `code`. */
export function isErrnoCode(error, code) {
  return Boolean(error && typeof error === 'object' && 'code' in error && error.code === code);
}

/** Returns true when `error` is an `ESRCH` errno object (process or process group already exited). */
export function isEsrchError(error) {
  return isErrnoCode(error, 'ESRCH');
}

/** Resolves the user's home directory from `env.HOME` or `os.homedir()`, returning `null` on failure. */
export function safeHomedir(env = process.env, logErr = defaultLogErr) {
  if (env.HOME && env.HOME.length > 0) {
    return env.HOME;
  }
  try {
    const dir = os.homedir();
    return dir.length > 0 ? dir : null;
  } catch (error) {
    logErr('failed to resolve home directory', error);
    return null;
  }
}

/** Returns true if `targetPath` exists on disk (including broken symlinks via `lstatSync`). */
export function pathExistsOrSymlink(targetPath, logErr = defaultLogErr) {
  try {
    fs.lstatSync(targetPath);
    return true;
  } catch (error) {
    if (isErrnoCode(error, 'ENOENT')) {
      return false;
    }
    logErr(`failed to stat ${targetPath}`, error);
    return false;
  }
}

/** Returns true if `targetPath` resolves to an existing executable regular file (`X_OK`). */
export function isExecutableFile(targetPath, logErr = defaultLogErr) {
  try {
    if (!fs.statSync(targetPath).isFile()) return false;
    fs.accessSync(targetPath, fs.constants.X_OK);
    return true;
  } catch (error) {
    if (
      isErrnoCode(error, 'ENOENT') ||
      isErrnoCode(error, 'EACCES') ||
      isErrnoCode(error, 'ENOTDIR')
    ) {
      return false;
    }
    logErr(`failed to check executable ${targetPath}`, error);
    return false;
  }
}

/** Resolves `$OWO_HOME` (`env.OWO_HOME`, then `~/.owo`, then legacy `~/context`, else `~/.owo`), or `null` without HOME. */
export function resolveOwoHome(env = process.env, logErr = defaultLogErr) {
  if (env.OWO_HOME && env.OWO_HOME.length > 0) {
    return stripTrailingSlashes(env.OWO_HOME);
  }
  const homeDir = safeHomedir(env, logErr);
  if (!homeDir) return null;
  const dotOwo = path.join(homeDir, '.owo');
  if (pathExistsOrSymlink(dotOwo, logErr)) return dotOwo;
  const legacyContext = path.join(homeDir, 'context');
  if (pathExistsOrSymlink(legacyContext, logErr)) return legacyContext;
  return dotOwo;
}

/** Destroys optional stdio streams on a `ChildProcess` so lingering pipes cannot keep the event loop alive. */
export function destroyChildStreams(child) {
  child?.stdin?.destroy();
  child?.stdout?.destroy();
  child?.stderr?.destroy();
}

/**
 * Signals a child's detached process group (`-pid`) and/or the direct child without risking `kill(0)` or `ESRCH` noise.
 * Attempts `-pid` even if the direct child already exited so detached grandchildren holding open pipes are reaped;
 * falls back to `child.kill(signal)` only while the direct child has not yet exited (avoiding PID reuse).
 */
export function terminateProcessGroup(child, signal = 'SIGKILL', options = {}) {
  const { processGroup = true, logErr = defaultLogErr } = options;
  // Guard pid > 0: signaling pid 0 or negative kills the caller's process group.
  if (
    !child ||
    typeof child.pid !== 'number' ||
    !Number.isSafeInteger(child.pid) ||
    child.pid <= 0
  ) {
    return;
  }
  if (processGroup) {
    try {
      process.kill(-child.pid, signal);
      return;
    } catch (error) {
      // Non-ESRCH/EPERM errors fall through to direct child.kill() if still live outside PGID child.pid.
      if (!isEsrchError(error) && !isErrnoCode(error, 'EPERM')) {
        logErr(`failed to signal process group -${child.pid}`, error);
      }
    }
  }
  if (child.exitCode !== null || child.signalCode !== null) {
    return;
  }
  try {
    child.kill(signal);
  } catch (error) {
    if (!isEsrchError(error)) {
      logErr(`failed to send ${signal} to child ${child.pid}`, error);
    }
  }
}

/** Appends `chunk` into `chunks` up to `maxOutputBytes` (or unbounded when undefined) and returns the new byte count. */
export function appendBounded(chunks, currentBytes, chunk, maxOutputBytes) {
  if (maxOutputBytes === undefined) {
    chunks.push(chunk);
    return currentBytes + chunk.length;
  }
  if (currentBytes >= maxOutputBytes) return currentBytes;
  const remaining = maxOutputBytes - currentBytes;
  const slice = chunk.length > remaining ? chunk.subarray(0, remaining) : chunk;
  chunks.push(slice);
  return currentBytes + slice.length;
}

/**
 * Runs a subprocess with optional stdin, wall-clock timeout, optional output byte cap, and detached process-group teardown.
 * Throws `RangeError` if `maxOutputBytes` is specified with a non-positive or non-integer value.
 */
export function runBoundedCommand(cmd, args, options = {}) {
  const {
    cwd,
    env = process.env,
    stdin,
    timeoutMs = DEFAULT_BOUNDED_TIMEOUT_MS,
    maxOutputBytes,
    detached = true,
    combineStreams = false,
    logErr = defaultLogErr,
  } = options;

  if (
    maxOutputBytes !== undefined &&
    (typeof maxOutputBytes !== 'number' || !Number.isSafeInteger(maxOutputBytes) || maxOutputBytes <= 0)
  ) {
    throw new RangeError(`maxOutputBytes must be a positive safe integer, got ${String(maxOutputBytes)}`);
  }

  const hasStdin = stdin !== undefined;
  const cap = maxOutputBytes;

  return new Promise((resolve) => {
    let settled = false;
    let timedOutFlag = false;
    let stdinError;
    let reapFallbackTimer = null;
    const outChunks = [];
    const errChunks = [];
    const combinedChunks = [];
    let outBytes = 0;
    let errBytes = 0;
    let combinedBytes = 0;

    let child;
    try {
      child = spawn(cmd, args, {
        cwd,
        env,
        stdio: [hasStdin ? 'pipe' : 'ignore', 'pipe', 'pipe'],
        detached,
      });
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      resolve({
        code: null,
        signal: null,
        stdout: '',
        stderr: '',
        combined: '',
        timedOut: false,
        error: `failed to spawn ${cmd}: ${detail}`,
        errorKind: 'spawn',
      });
      return;
    }

    const finish = (code, signal, timedOut, error, errorKind) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (reapFallbackTimer) {
        clearTimeout(reapFallbackTimer);
        reapFallbackTimer = null;
      }
      resolve({
        code,
        signal,
        stdout: Buffer.concat(outChunks).toString('utf8'),
        stderr: Buffer.concat(errChunks).toString('utf8'),
        combined: combineStreams ? Buffer.concat(combinedChunks).toString('utf8') : '',
        timedOut,
        error,
        errorKind,
      });
    };

    const armReapFallback = (onTimeout) => {
      if (reapFallbackTimer) {
        clearTimeout(reapFallbackTimer);
      }
      // Wait for kernel waitpid/close so caller never observes a lingering zombie PID.
      reapFallbackTimer = setTimeout(onTimeout, REAP_FALLBACK_MS);
      reapFallbackTimer.unref();
    };

    const waitForDetachedGroupExit = (done) => {
      if (!detached || typeof child.pid !== 'number' || !Number.isSafeInteger(child.pid) || child.pid <= 0) {
        done();
        return;
      }
      const deadline = Date.now() + GROUP_REAP_WAIT_MS;
      const poll = () => {
        if (settled) return;
        let alive = false;
        try {
          process.kill(-child.pid, 0);
          alive = true;
        } catch (error) {
          alive = !isEsrchError(error);
        }
        if (!alive || Date.now() >= deadline) {
          done();
          return;
        }
        setTimeout(poll, 15);
      };
      poll();
    };

    const finishAfterGroupReap = (code, signal, timedOut, error, errorKind) => {
      waitForDetachedGroupExit(() => {
        finish(code, signal, timedOut, error, errorKind);
      });
    };

    const timer = setTimeout(() => {
      if (settled || timedOutFlag || stdinError !== undefined) return;
      timedOutFlag = true;
      terminateProcessGroup(child, 'SIGKILL', { processGroup: detached, logErr });
      destroyChildStreams(child);
      armReapFallback(() => {
        finishAfterGroupReap(null, 'SIGKILL', true, `${cmd} timed out after ${timeoutMs}ms`, 'timeout');
      });
    }, timeoutMs);

    child.stdout?.on('data', (chunk) => {
      outBytes = appendBounded(outChunks, outBytes, chunk, cap);
      if (combineStreams) {
        combinedBytes = appendBounded(combinedChunks, combinedBytes, chunk, cap);
      }
    });

    child.stderr?.on('data', (chunk) => {
      errBytes = appendBounded(errChunks, errBytes, chunk, cap);
      if (combineStreams) {
        combinedBytes = appendBounded(combinedChunks, combinedBytes, chunk, cap);
      }
    });

    if (hasStdin) {
      child.stdin?.on('error', (error) => {
        if (isErrnoCode(error, 'EPIPE')) return;
        if (settled || timedOutFlag || stdinError !== undefined) return;
        clearTimeout(timer);
        stdinError = error instanceof Error ? error.message : String(error);
        terminateProcessGroup(child, 'SIGKILL', { processGroup: detached, logErr });
        destroyChildStreams(child);
        armReapFallback(() => {
          finishAfterGroupReap(null, null, false, stdinError, 'stdin');
        });
      });
    }

    child.on('error', (error) => {
      const detail = error instanceof Error ? error.message : String(error);
      finish(null, null, false, `failed to spawn ${cmd}: ${detail}`, 'spawn');
    });

    child.on('close', (code, signal) => {
      if (timedOutFlag) {
        if (reapFallbackTimer) {
          clearTimeout(reapFallbackTimer);
          reapFallbackTimer = null;
        }
        finishAfterGroupReap(null, signal ?? 'SIGKILL', true, `${cmd} timed out after ${timeoutMs}ms`, 'timeout');
        return;
      }
      if (stdinError !== undefined) {
        if (reapFallbackTimer) {
          clearTimeout(reapFallbackTimer);
          reapFallbackTimer = null;
        }
        finishAfterGroupReap(null, signal, false, stdinError, 'stdin');
        return;
      }
      finish(code, signal, false, undefined, undefined);
    });

    if (hasStdin) {
      child.stdin?.end(stdin);
    }
  });
}
