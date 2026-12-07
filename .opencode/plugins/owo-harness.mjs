// OwO Harness OpenCode plugin (zero external dependencies).
// Serves both OpenCode V2 (`id` + `setup`) and V1 (`server()`).

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const currentDir = path.dirname(fileURLToPath(import.meta.url));
const pluginRoot = path.resolve(currentDir, '../..');
const rulesFilePath = path.join(pluginRoot, 'rules', 'AGENTS.md');
const skillsDirectoryPath = path.join(pluginRoot, 'skills');
const secretGuardPath = path.join(pluginRoot, 'scripts', 'secret-guard.sh');
const gitGuardPath = path.join(pluginRoot, 'scripts', 'git-guard.sh');
const GUARD_TIMEOUT_MS = 5000;

const OPENCODE_TOOL_MAP = Object.freeze(
  Object.assign(Object.create(null), {
    bash: 'Bash',
    shell: 'Bash',
    read: 'Read',
    write: 'Write',
    edit: 'Edit',
    multiedit: 'MultiEdit',
    notebookedit: 'NotebookEdit',
    grep: 'Grep',
    glob: 'Glob',
    list: 'Glob',
    ls: 'Glob',
    patch: 'apply_patch',
    apply_patch: 'apply_patch',
  }),
);

function loadExpandedRules(rootPath, rulesPath) {
  let rawRules;
  try {
    rawRules = fs.readFileSync(rulesPath, 'utf8');
  } catch (error) {
    throw new Error(
      `owo-harness: failed to read rules at ${rulesPath}: ${error.message}`,
      { cause: error },
    );
  }
  const expanded = rawRules.replaceAll('__PLUGIN_ROOT__', rootPath).trimEnd();
  return `${expanded}\n`;
}

function resolveWorkdir(rawWorkdir, baseCwd) {
  const homeDir = process.env.HOME || os.homedir();
  let expanded = rawWorkdir;
  if (expanded === '~') {
    expanded = homeDir;
  } else if (expanded.startsWith('~/')) {
    expanded = path.join(homeDir, expanded.slice(2));
  } else if (expanded.startsWith('~')) {
    return expanded;
  }
  return path.isAbsolute(expanded)
    ? path.normalize(expanded)
    : path.resolve(baseCwd, expanded);
}

function copyAliasKey(toolInput, rawArgs, camelKey, snakeKey) {
  if (rawArgs[camelKey] === undefined) return;
  if (toolInput[snakeKey] !== undefined && toolInput[snakeKey] !== rawArgs[camelKey]) {
    throw new Error(
      `owo-harness: conflicting tool arguments '${camelKey}' and '${snakeKey}' (fail-closed)`,
    );
  }
  toolInput[snakeKey] = rawArgs[camelKey];
}

function buildGuardPayload(first, second, defaultCwd) {
  const rawTool = first?.tool ?? first?.name ?? '';
  const rawArgs = second?.args !== undefined ? second.args : (first?.args ?? first?.input);

  const toolName =
    typeof rawTool === 'string'
      ? (OPENCODE_TOOL_MAP[rawTool.trim().toLowerCase()] ?? rawTool)
      : rawTool;

  let cwd =
    (typeof first?.cwd === 'string' && first.cwd) ||
    (typeof first?.directory === 'string' && first.directory) ||
    (typeof defaultCwd === 'string' && defaultCwd) ||
    process.cwd();

  let toolInput;
  if (rawArgs === undefined || rawArgs === null) {
    toolInput = {};
  } else if (typeof rawArgs === 'object' && !Array.isArray(rawArgs)) {
    toolInput = { ...rawArgs };
    copyAliasKey(toolInput, rawArgs, 'filePath', 'file_path');
    copyAliasKey(toolInput, rawArgs, 'notebookPath', 'notebook_path');
    copyAliasKey(toolInput, rawArgs, 'include', 'glob');
    copyAliasKey(toolInput, rawArgs, 'patchText', 'input');
    if (typeof rawArgs.workdir === 'string' && rawArgs.workdir) {
      const resolvedWorkdir = resolveWorkdir(rawArgs.workdir, cwd);
      if (
        toolInput.Cwd !== undefined &&
        toolInput.Cwd !== rawArgs.workdir &&
        toolInput.Cwd !== resolvedWorkdir
      ) {
        throw new Error(
          "owo-harness: conflicting tool arguments 'workdir' and 'Cwd' (fail-closed)",
        );
      }
      cwd = resolvedWorkdir;
      toolInput.Cwd = resolvedWorkdir;
    }
  } else {
    toolInput = rawArgs;
  }

  return { cwd, tool_name: toolName, tool_input: toolInput };
}

function parseGuardResponse(scriptName, stdout, allowEmptyStdout) {
  const trimmed = stdout.trim();
  if (trimmed === '{}' || (allowEmptyStdout && trimmed === '')) {
    return;
  }
  if (trimmed === '') {
    throw new Error(`owo-harness: ${scriptName} returned empty stdout (fail-closed)`);
  }

  let parsed;
  try {
    parsed = JSON.parse(trimmed);
  } catch (error) {
    throw new Error(
      `owo-harness: ${scriptName} returned malformed JSON: ${error.message} (fail-closed)`,
      { cause: error },
    );
  }

  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new Error(`owo-harness: ${scriptName} returned non-object JSON (fail-closed)`);
  }

  const hookOut = parsed.hookSpecificOutput;
  const decision =
    (hookOut && typeof hookOut === 'object' ? hookOut.permissionDecision : undefined) ??
    parsed.permissionDecision ??
    parsed.decision;

  if (decision === 'deny') {
    const reason =
      (hookOut && typeof hookOut === 'object' ? hookOut.permissionDecisionReason : '') ||
      parsed.permissionDecisionReason ||
      parsed.reason ||
      `${scriptName} denied tool call`;
    throw new Error(String(reason));
  }

  throw new Error(`owo-harness: ${scriptName} returned unexpected response (fail-closed)`);
}

function terminateChild(child) {
  if (child.pid) {
    try {
      process.kill(-child.pid, 'SIGKILL');
      return;
    } catch (error) {
      if (!error || error.code !== 'ESRCH') {
        child.kill('SIGKILL');
      }
      return;
    }
  }
  child.kill('SIGKILL');
}

function destroyStreams(child) {
  child.stdin.destroy();
  child.stdout.destroy();
  child.stderr.destroy();
}

function runGuardScript(scriptPath, payloadJson, { allowEmptyStdout }) {
  const scriptName = path.basename(scriptPath);
  return new Promise((resolve, reject) => {
    let settled = false;

    const child = spawn('bash', [scriptPath, 'claude'], {
      stdio: ['pipe', 'pipe', 'pipe'],
      detached: true,
    });

    const stdoutChunks = [];
    const stderrChunks = [];

    const finish = (error) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (error) {
        reject(error);
      } else {
        resolve();
      }
    };

    const timer = setTimeout(() => {
      terminateChild(child);
      destroyStreams(child);
      finish(
        new Error(
          `owo-harness: ${scriptName} timed out after ${GUARD_TIMEOUT_MS}ms (fail-closed)`,
        ),
      );
    }, GUARD_TIMEOUT_MS);

    child.stdout.on('data', (chunk) => stdoutChunks.push(chunk));
    child.stderr.on('data', (chunk) => stderrChunks.push(chunk));
    child.stdin.on('error', (error) => {
      if (error && error.code === 'EPIPE') return;
      terminateChild(child);
      destroyStreams(child);
      finish(
        new Error(
          `owo-harness: ${scriptName} stdin error: ${error.message} (fail-closed)`,
          { cause: error },
        ),
      );
    });

    child.on('error', (error) => {
      finish(
        new Error(
          `owo-harness: failed to spawn ${scriptName}: ${error.message} (fail-closed)`,
          { cause: error },
        ),
      );
    });

    child.on('close', (code, signal) => {
      if (settled) return;
      const stdout = Buffer.concat(stdoutChunks).toString('utf8');
      const stderr = Buffer.concat(stderrChunks).toString('utf8').trim();
      if (code !== 0) {
        const detail = stderr ? `: ${stderr}` : signal ? ` (signal ${signal})` : '';
        finish(
          new Error(
            `owo-harness: ${scriptName} exited with code ${code ?? 'null'}${detail} (fail-closed)`,
          ),
        );
        return;
      }
      try {
        parseGuardResponse(scriptName, stdout, allowEmptyStdout);
        finish();
      } catch (error) {
        finish(error);
      }
    });

    child.stdin.end(payloadJson);
  });
}

async function enforceToolGuards(first, second, defaultCwd) {
  const payload = buildGuardPayload(first, second, defaultCwd);
  const payloadJson = JSON.stringify(payload);
  await runGuardScript(secretGuardPath, payloadJson, { allowEmptyStdout: false });
  if (payload.tool_name === 'Bash') {
    await runGuardScript(gitGuardPath, payloadJson, { allowEmptyStdout: true });
  }
}

function stripWrappingQuotes(value) {
  const trimmed = value.trim();
  if (
    trimmed.length >= 2 &&
    ((trimmed.startsWith('"') && trimmed.endsWith('"')) ||
      (trimmed.startsWith("'") && trimmed.endsWith("'")))
  ) {
    return trimmed.slice(1, -1);
  }
  return trimmed;
}

function parseSkillMarkdown(rawContent, fallbackId, filePath) {
  const normalized = rawContent.replace(/\r\n/g, '\n');
  if (!normalized.startsWith('---\n')) {
    return {
      id: fallbackId,
      name: fallbackId,
      description: '',
      path: filePath,
      content: normalized.trim(),
    };
  }

  const frontmatterMatch = /^---\n([\s\S]*?)\n---[^\S\n]*(?:\n|$)([\s\S]*)$/.exec(normalized);
  if (!frontmatterMatch) {
    throw new Error(`owo-harness: unterminated YAML frontmatter in ${filePath}`);
  }

  const frontmatterLines = frontmatterMatch[1].split('\n');
  const body = frontmatterMatch[2].trim();
  const metadata = {};

  for (const line of frontmatterLines) {
    const match = /^([A-Za-z0-9_-]+):\s*(.*)$/.exec(line);
    if (!match) continue;
    metadata[match[1]] = stripWrappingQuotes(match[2]);
  }

  return {
    id: fallbackId,
    name: metadata.name || fallbackId,
    description: metadata.description || '',
    path: filePath,
    content: body,
  };
}

function loadSkills(skillsDir) {
  let entries;
  try {
    entries = fs.readdirSync(skillsDir, { withFileTypes: true });
  } catch (error) {
    throw new Error(
      `owo-harness: failed to list skills directory ${skillsDir}: ${error.message}`,
      { cause: error },
    );
  }

  const skills = [];
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    const skillFile = path.join(skillsDir, entry.name, 'SKILL.md');
    let rawContent;
    try {
      rawContent = fs.readFileSync(skillFile, 'utf8');
    } catch (error) {
      if (error && error.code === 'ENOENT') {
        continue;
      }
      throw new Error(
        `owo-harness: failed to read skill file ${skillFile}: ${error.message}`,
        { cause: error },
      );
    }
    skills.push(parseSkillMarkdown(rawContent, entry.name, skillFile));
  }

  return skills;
}

export default {
  id: 'owo-harness',

  async setup(ctx) {
    const rulesText = loadExpandedRules(pluginRoot, rulesFilePath);
    const skills = loadSkills(skillsDirectoryPath);

    await ctx.skill.transform((editor) => {
      for (const skill of skills) {
        editor.add(skill);
      }
    });

    const appendHarnessRules = (event) => {
      if (!Array.isArray(event.system)) {
        event.system = [];
      }
      event.system.push({ type: 'text', text: rulesText });
    };

    await ctx.session.hook('context', appendHarnessRules);
    await ctx.session.hook('compaction', appendHarnessRules);

    const defaultCwd = ctx?.directory || ctx?.worktree || '';
    await ctx.tool.hook('execute.before', async (input, output) => {
      await enforceToolGuards(input, output, defaultCwd);
    });
  },

  async server(input) {
    const rulesText = loadExpandedRules(pluginRoot, rulesFilePath);
    const defaultCwd = input?.directory || input?.worktree || '';

    return {
      config: async (config) => {
        if (!config.skills) {
          config.skills = {};
        }
        if (!Array.isArray(config.skills.paths)) {
          config.skills.paths = [];
        }
        if (!config.skills.paths.includes(skillsDirectoryPath)) {
          config.skills.paths.push(skillsDirectoryPath);
        }
      },

      'experimental.chat.system.transform': async (_input, output) => {
        if (!Array.isArray(output.system)) {
          output.system = [];
        }
        output.system.push(rulesText);
      },

      'tool.execute.before': async (toolInput, toolOutput) => {
        await enforceToolGuards(toolInput, toolOutput, defaultCwd);
      },
    };
  },
};
