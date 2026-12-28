// Git worktree lifecycle, RULE-036/RULE-039 writable-root containment (INV-4),
// atomic file writing (INV-7), and machine branch-handle resolution adapter.

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  CONTROL_OR_BIDI_RE,
  createStderrLogger,
  isErrnoCode,
  resolveOwoHome,
  runBoundedCommand,
  safeHomedir,
} from './runtime-helpers.mjs';
import {
  DEFAULT_CMD_TIMEOUT_MS,
  HANDLE_RE,
  MAX_HELPER_OUTPUT_BYTES,
  SubagentError,
  parseBranchHandleLine,
  validateRefName,
} from './subagent-core.mjs';

/** Owner-only directory permissions for isolated worktrees and scratchpad folders. */
const PRIVATE_DIR_MODE = 0o700;
/** Owner-only file permissions for atomically written Step-4 review outputs. */
const PRIVATE_FILE_MODE = 0o600;
/** Random byte length for temporary file suffixes during atomic rename writes. */
const TEMP_SUFFIX_BYTES = 4;
/** Maximum length of the sanitized hostname slug embedded in default actor IDs. */
const MAX_HOST_SLUG_LENGTH = 32;

const defaultPluginRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');
const logWorktreeErr = createStderrLogger('owo-subagent');

/** Runs a bounded `git` subprocess and returns trimmed stdout/stderr alongside exit metadata. */
async function runGitCommand(args, env) {
  const res = await runBoundedCommand('git', args, {
    env,
    timeoutMs: DEFAULT_CMD_TIMEOUT_MS,
    maxOutputBytes: MAX_HELPER_OUTPUT_BYTES,
    detached: true,
    logErr: logWorktreeErr,
  });
  return {
    ...res,
    stdout: res.stdout.trim(),
    stderr: res.stderr.trim(),
  };
}

/** Resolves the canonical path through the deepest existing ancestor so `/tmp -> /private/tmp` and ancestor symlinks normalize consistently. */
export function canonicalizePath(targetPath) {
  const resolved = path.resolve(targetPath);
  const trailing = [];
  let cursor = resolved;
  while (true) {
    try {
      const real = fs.realpathSync(cursor);
      return trailing.length === 0 ? real : path.join(real, ...trailing.reverse());
    } catch (error) {
      if (!isErrnoCode(error, 'ENOENT')) {
        const detail = error instanceof Error ? error.message : String(error);
        throw new SubagentError('INVALID_INPUT', `cannot resolve path '${targetPath}': ${detail}`, {
          cause: error,
        });
      }
      const parent = path.dirname(cursor);
      if (parent === cursor) {
        return resolved;
      }
      trailing.push(path.basename(cursor));
      cursor = parent;
    }
  }
}

/** Returns true when `candidate` equals `ancestor` or sits strictly inside `ancestor` (case-insensitive for APFS). */
export function isSameOrInsidePath(candidate, ancestor) {
  const a = candidate.toLowerCase();
  const b = ancestor.toLowerCase();
  return a === b || a.startsWith(`${b}${path.sep}`);
}

/** Resolves `segments` beneath `rootDir` and throws `INVALID_INPUT` if the resolved path escapes `rootDir`. */
export function resolveContainedPath(rootDir, ...segments) {
  const resolvedRoot = path.resolve(rootDir);
  const target = path.resolve(resolvedRoot, ...segments);
  if (target !== resolvedRoot && !target.startsWith(`${resolvedRoot}${path.sep}`)) {
    throw new SubagentError('INVALID_INPUT', `path '${target}' escapes root '${resolvedRoot}'`);
  }
  return target;
}

/**
 * Enforces `RULE-036`/`RULE-039` writable-root containment on custom Pi tool filesystem outputs
 * (`owo-guard.ts` `secret-guard.sh` does not inspect custom tool schema keys).
 */
export function assertSafeWritableRoot(targetPath, label, env, pluginRoot = defaultPluginRoot) {
  if (typeof targetPath !== 'string' || targetPath.trim().length === 0 || CONTROL_OR_BIDI_RE.test(targetPath)) {
    throw new SubagentError('INVALID_INPUT', `invalid ${label} path`);
  }
  const canonical = canonicalizePath(targetPath);
  const rootDir = path.parse(canonical).root;
  if (canonical === rootDir) {
    throw new SubagentError('INVALID_INPUT', `${label} cannot be filesystem root '${canonical}'`);
  }

  const forbidden = [
    { path: canonicalizePath(pluginRoot), reason: 'RULE-039 plugin root is read-only' },
  ];
  const owoHome = resolveOwoHome(env, logWorktreeErr);
  if (owoHome) {
    forbidden.push(
      { path: canonicalizePath(path.join(owoHome, 'repos')), reason: 'RULE-039 $OWO_HOME/repos is read-only' },
      { path: canonicalizePath(path.join(owoHome, 'credentials')), reason: 'RULE-036 $OWO_HOME/credentials is protected' },
    );
  }
  const home = safeHomedir(env, logWorktreeErr);
  if (home) {
    const realHome = canonicalizePath(home);
    if (canonical.toLowerCase() === realHome.toLowerCase()) {
      throw new SubagentError('INVALID_INPUT', `${label} cannot be HOME directory '${canonical}'`);
    }
    for (const secretDir of ['.ssh', '.aws', '.gnupg']) {
      forbidden.push({
        path: canonicalizePath(path.join(home, secretDir)),
        reason: `RULE-036 ~/${secretDir} is protected`,
      });
    }
  }

  for (const rule of forbidden) {
    if (isSameOrInsidePath(canonical, rule.path)) {
      throw new SubagentError('INVALID_INPUT', `refusing ${label} '${targetPath}': ${rule.reason}`);
    }
  }
  return canonical;
}

/** Verifies `worktreePath` is safe to write and sits completely outside `repoPath` (`RULE-034`). */
export function assertWorktreeOutsideRepo(repoPath, worktreePath, env, pluginRoot = defaultPluginRoot) {
  const canonicalRepo = canonicalizePath(repoPath);
  const canonicalWorktree = assertSafeWritableRoot(worktreePath, 'worktreePath', env, pluginRoot);
  if (isSameOrInsidePath(canonicalWorktree, canonicalRepo) || isSameOrInsidePath(canonicalRepo, canonicalWorktree)) {
    throw new SubagentError(
      'WORKTREE_ERROR',
      `worktreePath '${canonicalWorktree}' must sit outside tracked repo '${canonicalRepo}' (RULE-034)`,
    );
  }
  return { canonicalRepo, canonicalWorktree };
}

/** Returns true if git ref `ref` resolves inside `repoPath`. */
async function gitRefExists(repoPath, ref, env) {
  const res = await runGitCommand(['-C', repoPath, 'rev-parse', '--verify', '--quiet', ref], env);
  return res.code === 0;
}

/** Fetches `origin` (unless `skipFetch`) and resolves the worktree base ref (`explicitBaseRef`, `origin/main`, `main`, or `HEAD`). */
async function resolveWorktreeBaseRef(repoPath, explicitBaseRef, skipFetch, env) {
  const remoteCheck = await runGitCommand(['-C', repoPath, 'remote'], env);
  const hasOrigin =
    remoteCheck.code === 0 &&
    remoteCheck.stdout
      .split('\n')
      .map((l) => l.trim())
      .includes('origin');

  if (hasOrigin && !skipFetch) {
    const fetchRes = await runGitCommand(['-C', repoPath, 'fetch', 'origin'], env);
    if (fetchRes.code !== 0) {
      throw new SubagentError(
        'WORKTREE_ERROR',
        `git fetch origin failed in ${repoPath}: ${fetchRes.stderr || fetchRes.error || 'unknown error'}`,
      );
    }
  }

  if (explicitBaseRef) {
    if (await gitRefExists(repoPath, explicitBaseRef, env)) {
      return explicitBaseRef;
    }
    throw new SubagentError('WORKTREE_ERROR', `baseRef '${explicitBaseRef}' does not exist in ${repoPath}`);
  }

  for (const candidate of ['origin/main', 'main', 'HEAD']) {
    if (await gitRefExists(repoPath, candidate, env)) {
      return candidate;
    }
  }
  throw new SubagentError('WORKTREE_ERROR', `unable to resolve base ref in ${repoPath}`);
}

/** Creates an isolated git worktree on a new branch outside `repoPath` (`INV-4`). */
export async function createTicketWorktree(options, env = process.env, pluginRoot = defaultPluginRoot) {
  const branch = validateRefName(options.branch, 'branch');
  if (!branch) {
    throw new SubagentError('INVALID_INPUT', 'branch is required');
  }
  const { canonicalRepo, canonicalWorktree } = assertWorktreeOutsideRepo(
    options.repoPath,
    options.worktreePath,
    env,
    pluginRoot,
  );
  if (fs.existsSync(canonicalWorktree)) {
    throw new SubagentError('WORKTREE_ERROR', `worktreePath already exists: ${canonicalWorktree}`);
  }

  const baseRef = await resolveWorktreeBaseRef(
    canonicalRepo,
    validateRefName(options.baseRef, 'baseRef'),
    Boolean(options.skipFetch),
    env,
  );

  fs.mkdirSync(path.dirname(canonicalWorktree), { recursive: true, mode: PRIVATE_DIR_MODE });
  const addRes = await runGitCommand(
    ['-C', canonicalRepo, 'worktree', 'add', '-b', branch, '--', canonicalWorktree, baseRef],
    env,
  );
  if (addRes.code !== 0) {
    throw new SubagentError(
      'WORKTREE_ERROR',
      `git worktree add failed for ${branch}: ${addRes.stderr || addRes.error || 'unknown error'}`,
    );
  }
  return { worktreePath: canonicalWorktree, branch, baseRef };
}

/** Force-removes a ticket worktree, prunes stale worktree metadata, and optionally deletes its local branch. */
export async function removeTicketWorktree(options, env = process.env, pluginRoot = defaultPluginRoot) {
  const { canonicalRepo, canonicalWorktree } = assertWorktreeOutsideRepo(
    options.repoPath,
    options.worktreePath,
    env,
    pluginRoot,
  );
  const removeRes = await runGitCommand(
    ['-C', canonicalRepo, 'worktree', 'remove', '--force', '--', canonicalWorktree],
    env,
  );
  if (removeRes.code !== 0 && fs.existsSync(canonicalWorktree)) {
    try {
      fs.rmSync(canonicalWorktree, { recursive: true, force: true });
    } catch (error) {
      logWorktreeErr(`failed to rm lingering worktree ${canonicalWorktree}`, error);
    }
  }

  const pruneRes = await runGitCommand(['-C', canonicalRepo, 'worktree', 'prune'], env);
  if (pruneRes.code !== 0) {
    logWorktreeErr('git worktree prune failed', pruneRes.stderr || pruneRes.error || `code ${pruneRes.code}`);
  }

  if (options.deleteBranch && options.branch) {
    const branch = validateRefName(options.branch, 'branch');
    if (branch) {
      const branchRes = await runGitCommand(['-C', canonicalRepo, 'branch', '-D', '--', branch], env);
      if (branchRes.code !== 0 && !branchRes.stderr.includes('not found')) {
        logWorktreeErr(`failed to delete local branch ${branch}`, branchRes.stderr || branchRes.error);
      }
    }
  }
}

/** Writes UTF-8 `content` to a sibling temp file (`0600`) and atomically renames it onto `targetPath` (`INV-7`). */
export function writeFileAtomically(targetPath, content, logErr = logWorktreeErr) {
  const dir = path.dirname(targetPath);
  const tmpPath = path.join(
    dir,
    `.tmp-${path.basename(targetPath)}-${crypto.randomBytes(TEMP_SUFFIX_BYTES).toString('hex')}`,
  );
  try {
    fs.writeFileSync(tmpPath, content, { encoding: 'utf8', mode: PRIVATE_FILE_MODE });
    fs.renameSync(tmpPath, targetPath);
  } catch (error) {
    try {
      if (fs.existsSync(tmpPath)) fs.unlinkSync(tmpPath);
    } catch (unlinkErr) {
      logErr(`failed to unlink temp file ${tmpPath}`, unlinkErr);
    }
    throw error;
  }
}

/** Resolves the branch handle prefix (`explicit` -> `OWO_HANDLE` -> `$OWO_HOME/machine.env` -> `USER`/`LOGNAME` -> `'agent'`). */
export function resolveBranchHandle(explicit, env, logErr = logWorktreeErr) {
  if (explicit !== undefined) {
    const clean = explicit.trim().toLowerCase();
    if (!HANDLE_RE.test(clean) || clean.includes('..')) {
      throw new SubagentError('INVALID_INPUT', `invalid branchHandle '${explicit}'`);
    }
    return clean;
  }

  const fromEnv = env.OWO_HANDLE?.trim().toLowerCase();
  if (fromEnv && HANDLE_RE.test(fromEnv) && !fromEnv.includes('..')) {
    return fromEnv;
  }

  const owoHome = resolveOwoHome(env, logErr);
  if (owoHome) {
    const machineEnvPath = path.join(owoHome, 'machine.env');
    try {
      const content = fs.readFileSync(machineEnvPath, 'utf8');
      for (const rawLine of content.split('\n')) {
        const parsed = parseBranchHandleLine(rawLine);
        if (parsed) return parsed;
      }
    } catch (error) {
      if (!isErrnoCode(error, 'ENOENT')) {
        logErr(`failed to read ${machineEnvPath}`, error);
      }
    }
  }

  const user = (env.USER || env.LOGNAME || 'agent')
    .toLowerCase()
    .replace(/[^a-z0-9._-]/g, '');
  return HANDLE_RE.test(user) ? user : 'agent';
}

/** Returns a sanitized lowercase hostname slug (`<= MAX_HOST_SLUG_LENGTH` chars), falling back to `'localhost'`. */
export function defaultHostSlug(logErr = logWorktreeErr) {
  try {
    const host = os.hostname().toLowerCase().replace(/[^a-z0-9.-]/g, '').slice(0, MAX_HOST_SLUG_LENGTH);
    return host || 'localhost';
  } catch (error) {
    logErr('failed to resolve hostname', error);
    return 'localhost';
  }
}
