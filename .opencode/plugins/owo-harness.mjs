// OwO Harness OpenCode plugin (zero external dependencies).
// Serves both OpenCode V2 (`id` + `setup`) and V1 (`server()`).

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { enforceToolGuards } from '../../scripts/lib/js/guard-bridge.mjs';

const currentDir = path.dirname(fileURLToPath(import.meta.url));
const pluginRoot = path.resolve(currentDir, '../..');
const rulesFilePath = path.join(pluginRoot, 'rules', 'AGENTS.md');
const skillsDirectoryPath = path.join(pluginRoot, 'skills');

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

async function enforceOpenCodeToolGuards(first, second, defaultCwd) {
  const rawTool = first?.tool ?? first?.name ?? '';
  const rawArgs = second?.args !== undefined ? second.args : (first?.args ?? first?.input);
  const baseCwd =
    (typeof first?.cwd === 'string' && first.cwd) ||
    (typeof first?.directory === 'string' && first.directory) ||
    (typeof defaultCwd === 'string' && defaultCwd) ||
    process.cwd();

  await enforceToolGuards({
    pluginRoot,
    rawTool,
    rawArgs,
    baseCwd,
    prefix: 'owo-harness',
  });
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
      await enforceOpenCodeToolGuards(input, output, defaultCwd);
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
        await enforceOpenCodeToolGuards(toolInput, toolOutput, defaultCwd);
      },
    };
  },
};
