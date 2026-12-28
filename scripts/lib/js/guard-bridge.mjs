// Canonical zero-dependency PreToolUse guard-bridge shared by Pi (.pi/extensions/owo-guard.ts)
// and OpenCode (.opencode/plugins/owo-harness.mjs).
// Enforces fail-closed alias-conflict rejection, host-supported cwd validation, non-object
// rejection, CLAUDE/CODEX_PLUGIN_ROOT scrubbing, leading-@ path re-checking, and bounded
// process-group execution of secret-guard.sh and git-guard.sh while keeping the zero-token allow hot path.

import path from 'node:path';
import {
  runBoundedCommand,
  safeHomedir,
  stripTrailingSlashes,
} from './runtime-helpers.mjs';

/** Per-invocation wall-clock timeout (ms) for secret-guard.sh, git-guard.sh, and session-checks.sh. */
export const GUARD_TIMEOUT_MS = 5000;

/** All tool_input path keys checked for leading `@` file-mention prefixes across harnesses. */
const PATH_KEYS = Object.freeze([
  'path',
  'file_path',
  'Path',
  'notebook_path',
  'AbsolutePath',
  'TargetFile',
  'SearchPath',
  'SearchDirectory',
]);

/** All working-directory alias keys accepted by tool schemas across harnesses. */
const ALL_CWD_KEYS = Object.freeze(['workdir', 'cwd', 'Cwd']);

/** Canonical lowercase tool-name translation table mapping Pi/OpenCode tool names to guard script names. */
const CANONICAL_TOOL_MAP = Object.freeze(
  Object.assign(Object.create(null), {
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

/** Expands `~`/`~/` against `safeHomedir` and resolves relative workdirs against `baseCwd`. */
export function resolveWorkdir(rawWorkdir, baseCwd, env = process.env, logErr) {
  const homeDir = safeHomedir(env, logErr);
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

/** Throws fail-closed when both `keyA` and `keyB` are present on `toolInput` with different values. */
function assertNoConflict(toolInput, keyA, keyB, prefix = 'owo-guard') {
  if (
    toolInput[keyA] !== undefined &&
    toolInput[keyB] !== undefined &&
    toolInput[keyA] !== toolInput[keyB]
  ) {
    throw new Error(
      `${prefix}: conflicting tool arguments '${keyA}' and '${keyB}' (fail-closed)`,
    );
  }
}

/** Copies `sourceKey` onto `targetKey` after asserting they do not conflict. */
function copyAliasKey(toolInput, sourceKey, targetKey, prefix = 'owo-guard') {
  if (toolInput[sourceKey] === undefined) return;
  assertNoConflict(toolInput, sourceKey, targetKey, prefix);
  toolInput[targetKey] = toolInput[sourceKey];
}

/**
 * Normalizes a raw Pi or OpenCode tool invocation into the `{ cwd, tool_name, tool_input }` guard payload.
 * Fails closed on missing tool names, non-object args, conflicting aliases, empty-vs-nonempty cwd aliases,
 * non-string cwd aliases, or unsupported cwd aliases (outside `allowedCwdKeys`) that disagree with the effective cwd.
 */
export function buildGuardPayload({
  rawTool,
  rawArgs,
  baseCwd,
  prefix = 'owo-guard',
  env = process.env,
  allowedCwdKeys = ALL_CWD_KEYS,
  logErr,
}) {
  if (typeof rawTool !== 'string' || rawTool.trim().length === 0) {
    throw new Error(`${prefix}: missing or invalid toolName (fail-closed)`);
  }
  const normalizedTool = rawTool.trim();
  const toolName = CANONICAL_TOOL_MAP[normalizedTool.toLowerCase()] ?? normalizedTool;

  let cwd = typeof baseCwd === 'string' && baseCwd.length > 0 ? baseCwd : process.cwd();
  const resolvedBaseCwd = stripTrailingSlashes(path.resolve(cwd));
  let toolInput;

  if (rawArgs === undefined || rawArgs === null) {
    toolInput = {};
  } else if (typeof rawArgs === 'object' && !Array.isArray(rawArgs)) {
    toolInput = { ...rawArgs };
    copyAliasKey(toolInput, 'filePath', 'file_path', prefix);
    copyAliasKey(toolInput, 'notebookPath', 'notebook_path', prefix);
    copyAliasKey(toolInput, 'include', 'glob', prefix);
    copyAliasKey(toolInput, 'patchText', 'input', prefix);
    assertNoConflict(toolInput, 'path', 'file_path', prefix);
    assertNoConflict(toolInput, 'path', 'Path', prefix);
    assertNoConflict(toolInput, 'file_path', 'Path', prefix);
    assertNoConflict(toolInput, 'command', 'CommandLine', prefix);

    const cwdAliases = [];
    for (const key of ALL_CWD_KEYS) {
      const value = rawArgs[key];
      if (value === undefined) continue;
      if (typeof value !== 'string') {
        throw new Error(`${prefix}: tool argument '${key}' must be a string (fail-closed)`);
      }
      const effective =
        value.length > 0 ? resolveWorkdir(value, cwd, env, logErr) : resolvedBaseCwd;
      cwdAliases.push({ key, effective, nonEmpty: value.length > 0 });
    }
    if (cwdAliases.length > 0) {
      const first = cwdAliases[0];
      for (const other of cwdAliases.slice(1)) {
        if (other.effective !== first.effective) {
          throw new Error(
            `${prefix}: conflicting tool arguments '${first.key}' and '${other.key}' (fail-closed)`,
          );
        }
      }
      const supported = cwdAliases.filter((entry) => allowedCwdKeys.includes(entry.key));
      const effectiveAllowed = supported.length > 0 ? supported[0].effective : resolvedBaseCwd;
      for (const entry of cwdAliases) {
        if (!allowedCwdKeys.includes(entry.key) && entry.effective !== effectiveAllowed) {
          throw new Error(
            `${prefix}: unsupported tool argument '${entry.key}' disagrees with effective working directory (fail-closed)`,
          );
        }
      }
      if (supported.some((entry) => entry.nonEmpty)) {
        cwd = effectiveAllowed;
        toolInput.Cwd = effectiveAllowed;
      }
    }
  } else {
    throw new Error(`${prefix}: tool input must be an object (fail-closed)`);
  }

  return { cwd, tool_name: toolName, tool_input: toolInput };
}

/** Returns a shallow clone with leading `@` stripped from any `PATH_KEYS` value, or `null` if unchanged. */
export function stripLeadingAtPaths(payload) {
  let changed = false;
  const nextInput = { ...payload.tool_input };
  for (const key of PATH_KEYS) {
    const value = nextInput[key];
    if (typeof value === 'string' && value.startsWith('@') && value.length > 1) {
      nextInput[key] = value.slice(1);
      changed = true;
    }
  }
  return changed ? { ...payload, tool_input: nextInput } : null;
}

/** Pins `PLUGIN_ROOT` and scrubs ambient `CLAUDE_PLUGIN_ROOT`/`CODEX_PLUGIN_ROOT` so decoy roots cannot hijack guards. */
export function guardChildEnv(pluginRoot, baseEnv = process.env) {
  return {
    ...baseEnv,
    PLUGIN_ROOT: pluginRoot,
    CLAUDE_PLUGIN_ROOT: '',
    CODEX_PLUGIN_ROOT: '',
  };
}

/** Parses guard script JSON stdout fail-closed: allows `{}` (or empty stdout when `allowEmptyStdout`), throws on deny or unexpected output. */
export function parseGuardResponse(scriptName, stdout, allowEmptyStdout, prefix = 'owo-guard') {
  const trimmed = stdout.trim();
  if (trimmed === '{}' || (allowEmptyStdout && trimmed === '')) {
    return;
  }
  if (trimmed === '') {
    throw new Error(`${prefix}: ${scriptName} returned empty stdout (fail-closed)`);
  }

  let parsed;
  try {
    parsed = JSON.parse(trimmed);
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    throw new Error(`${prefix}: ${scriptName} returned malformed JSON: ${detail} (fail-closed)`, {
      cause: error,
    });
  }

  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new Error(`${prefix}: ${scriptName} returned non-object JSON (fail-closed)`);
  }

  const hookOut =
    parsed.hookSpecificOutput &&
    typeof parsed.hookSpecificOutput === 'object' &&
    !Array.isArray(parsed.hookSpecificOutput)
      ? parsed.hookSpecificOutput
      : undefined;

  const decision =
    hookOut?.permissionDecision ?? parsed.permissionDecision ?? parsed.decision;

  if (decision === 'deny') {
    const reason =
      hookOut?.permissionDecisionReason ||
      parsed.permissionDecisionReason ||
      parsed.reason ||
      `${scriptName} denied tool call`;
    throw new Error(String(reason));
  }

  throw new Error(`${prefix}: ${scriptName} returned unexpected response (fail-closed)`);
}

/** Spawns a single guard hook script with scrubbed env and fails closed on timeout, spawn/stdin error, nonzero exit, or deny. */
async function runGuardScript({
  scriptPath,
  payloadJson,
  pluginRoot,
  allowEmptyStdout,
  prefix = 'owo-guard',
  timeoutMs = GUARD_TIMEOUT_MS,
  env = process.env,
  logErr,
}) {
  const scriptName = path.basename(scriptPath);
  const res = await runBoundedCommand('bash', [scriptPath, 'claude'], {
    stdin: payloadJson,
    env: guardChildEnv(pluginRoot, env),
    timeoutMs,
    detached: true,
    logErr,
  });

  if (res.timedOut) {
    throw new Error(`${prefix}: ${scriptName} timed out after ${timeoutMs}ms (fail-closed)`);
  }
  if (res.errorKind === 'stdin') {
    throw new Error(`${prefix}: ${scriptName} stdin error: ${res.error} (fail-closed)`);
  }
  if (res.error) {
    throw new Error(`${prefix}: failed to spawn ${scriptName}: ${res.error} (fail-closed)`);
  }
  if (res.code !== 0) {
    const stderr = res.stderr.trim();
    const detail = stderr ? `: ${stderr}` : res.signal ? ` (signal ${res.signal})` : '';
    throw new Error(
      `${prefix}: ${scriptName} exited with code ${res.code ?? 'null'}${detail} (fail-closed)`,
    );
  }
  parseGuardResponse(scriptName, res.stdout, allowEmptyStdout, prefix);
}

/** Enforces `secret-guard.sh` (plus leading-`@` re-check) and `git-guard.sh` (for `Bash`) fail-closed. */
export async function enforceToolGuards({
  pluginRoot,
  rawTool,
  rawArgs,
  baseCwd,
  prefix = 'owo-guard',
  timeoutMs = GUARD_TIMEOUT_MS,
  env = process.env,
  allowedCwdKeys = ALL_CWD_KEYS,
  logErr,
}) {
  const payload = buildGuardPayload({
    rawTool,
    rawArgs,
    baseCwd,
    prefix,
    env,
    allowedCwdKeys,
    logErr,
  });
  const payloadJson = JSON.stringify(payload);
  const secretGuardPath = path.join(pluginRoot, 'scripts', 'secret-guard.sh');
  const gitGuardPath = path.join(pluginRoot, 'scripts', 'git-guard.sh');
  const common = { pluginRoot, prefix, timeoutMs, env, logErr };

  await runGuardScript({
    ...common,
    scriptPath: secretGuardPath,
    payloadJson,
    allowEmptyStdout: false,
  });

  const atStripped = stripLeadingAtPaths(payload);
  if (atStripped) {
    await runGuardScript({
      ...common,
      scriptPath: secretGuardPath,
      payloadJson: JSON.stringify(atStripped),
      allowEmptyStdout: false,
    });
  }

  if (payload.tool_name === 'Bash') {
    await runGuardScript({
      ...common,
      scriptPath: gitGuardPath,
      payloadJson,
      allowEmptyStdout: true,
    });
  }
}
