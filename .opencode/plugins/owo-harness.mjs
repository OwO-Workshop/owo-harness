// OwO Harness OpenCode plugin (zero external dependencies).
// Serves both OpenCode V2 (`id` + `setup`) and V1 (`server()`).

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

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
  return rawRules.replaceAll('__PLUGIN_ROOT__', rootPath);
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

  const closingIdx = normalized.indexOf('\n---\n', 4);
  if (closingIdx === -1) {
    throw new Error(`owo-harness: unterminated YAML frontmatter in ${filePath}`);
  }

  const frontmatterLines = normalized.slice(4, closingIdx).split('\n');
  const body = normalized.slice(closingIdx + 5).trim();
  const metadata = {};

  for (let index = 0; index < frontmatterLines.length; index += 1) {
    const line = frontmatterLines[index];
    const match = /^([A-Za-z0-9_-]+):\s*(.*)$/.exec(line);
    if (!match) continue;
    const key = match[1];
    const rawValue = match[2].trim();

    if (rawValue === '>' || rawValue === '>-' || rawValue === '|' || rawValue === '|-') {
      const blockLines = [];
      while (index + 1 < frontmatterLines.length) {
        const nextLine = frontmatterLines[index + 1];
        if (nextLine === '' || /^\s+/.test(nextLine)) {
          blockLines.push(nextLine.trim());
          index += 1;
        } else {
          break;
        }
      }
      const separator = rawValue.startsWith('>') ? ' ' : '\n';
      metadata[key] = blockLines.filter((entry) => entry.length > 0).join(separator);
    } else {
      metadata[key] = stripWrappingQuotes(rawValue);
    }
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
  },

  async server() {
    const rulesText = loadExpandedRules(pluginRoot, rulesFilePath);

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
        if (output.system.length > 0) {
          output.system[output.system.length - 1] += `\n\n${rulesText}`;
        } else {
          output.system.push(rulesText);
        }
      },
    };
  },
};
