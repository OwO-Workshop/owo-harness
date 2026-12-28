// Shared zero-dependency runtime helpers for OwO Harness JS/TS adapters (Pi & OpenCode).
// Uses Node built-ins only; consolidates HOME/OWO_HOME resolution, path checks,
// safe process-group teardown (pid > 0, clean ESRCH handling), and bounded command execution.

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export const CONTROL_OR_BIDI_RE = /[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]/;

const DEFAULT_BOUNDED_TIMEOUT_MS = 30_000;

function defaultLogErr(context, error) {
  const detail = error instanceof Error ? error.message : String(error);
  process.stderr.write(`owo-runtime: ${context}: ${detail}\n`);
}

export function stripTrailingSlashes(candidate) {
  let result = candidate;
  while (result.length > 1 && result.endsWith('/')) {
    result = result.slice(0, -1);
  }
  return result;
}

export function isErrnoCode(error, code) {
  return Boolean(error && typeof error === 'object' && 'code' in error && error.code === code);
}

export function isEsrchError(error) {
  return isErrnoCode(error, 'ESRCH');
}

export function safeHomedir(env = process.env, logErr = defaultLogErr) {
  if (env.HOME && env.HOME.length > 0) {
    return env.HOME;
  }
  try {
    return os.homedir();
  } catch (error) {
    logErr('failed to resolve home directory', error);
    return '';
  }
}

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

export function destroyChildStreams(child) {
  child?.stdin?.destroy();
  child?.stdout?.destroy();
  child?.stderr?.destroy();
}

export function terminateProcessGroup(child, signal = 'SIGKILL', options = {}) {
  const { processGroup = true, logErr = defaultLogErr } = options;
  // Guard pid > 0: signaling pid 0 or negative kills the caller's process group.
  if (
    !child ||
    typeof child.pid !== 'number' ||
    !Number.isFinite(child.pid) ||
    child.pid <= 0 ||
    child.exitCode !== null ||
    child.signalCode !== null
  ) {
    return;
  }
  if (processGroup) {
    try {
      process.kill(-child.pid, signal);
      return;
    } catch (error) {
      if (isEsrchError(error)) {
        return;
      }
    }
  }
  try {
    child.kill(signal);
  } catch (error) {
    if (!isEsrchError(error)) {
      logErr(`failed to send ${signal} to child ${child.pid}`, error);
    }
  }
}

function appendBounded(chunks, currentBytes, chunk, maxOutputBytes) {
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

  const hasStdin = stdin !== undefined;
  const cap =
    typeof maxOutputBytes === 'number' && Number.isSafeInteger(maxOutputBytes) && maxOutputBytes > 0
      ? maxOutputBytes
      : undefined;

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
      if (reapFallbackTimer) clearTimeout(reapFallbackTimer);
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

    const timer = setTimeout(() => {
      timedOutFlag = true;
      terminateProcessGroup(child, 'SIGKILL', { processGroup: detached, logErr });
      destroyChildStreams(child);
      // Wait for kernel waitpid/close so caller never observes a lingering zombie PID.
      reapFallbackTimer = setTimeout(() => {
        finish(null, 'SIGKILL', true, `${cmd} timed out after ${timeoutMs}ms`, 'timeout');
      }, 250);
      reapFallbackTimer.unref();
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
        stdinError = error instanceof Error ? error.message : String(error);
        terminateProcessGroup(child, 'SIGKILL', { processGroup: detached, logErr });
        destroyChildStreams(child);
        reapFallbackTimer = setTimeout(() => {
          finish(null, null, false, stdinError, 'stdin');
        }, 250);
        reapFallbackTimer.unref();
      });
    }

    child.on('error', (error) => {
      const detail = error instanceof Error ? error.message : String(error);
      finish(null, null, false, `failed to spawn ${cmd}: ${detail}`, 'spawn');
    });

    child.on('close', (code, signal) => {
      if (timedOutFlag) {
        finish(null, signal ?? 'SIGKILL', true, `${cmd} timed out after ${timeoutMs}ms`, 'timeout');
        return;
      }
      if (stdinError !== undefined) {
        finish(null, signal, false, stdinError, 'stdin');
        return;
      }
      finish(code, signal, false, undefined, undefined);
    });

    if (hasStdin) {
      child.stdin?.end(stdin);
    }
  });
}
