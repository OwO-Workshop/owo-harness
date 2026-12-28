// Pure scheduling, input validation, collision gating, issue/arg parsing, prompt builders,
// and strict 0x0A byte-level JSONL framing core for .pi/extensions/owo-subagent.ts.
// Contains zero filesystem, subprocess, or network I/O.

import path from 'node:path';
import { CONTROL_OR_BIDI_RE } from './runtime-helpers.mjs';

export class SubagentError extends Error {
  constructor(code, message) {
    super(message);
    this.name = 'SubagentError';
    this.code = code;
  }
}

export const MAX_RPC_LINE_BYTES = 4 * 1024 * 1024;
export const MAX_CAPTURED_MESSAGES = 128;
export const MAX_PROTOCOL_ERRORS = 32;
export const MAX_TOOL_TEXT_BYTES = 16 * 1024;
// Node timers clamp values above signed 32-bit max to 1ms, so enforce <= 2^31-1.
export const MAX_TIMEOUT_MS = 2_147_483_647;
export const DEFAULT_WORKER_TIMEOUT_MS = 30 * 60 * 1000;
export const DEFAULT_REVIEW_TIMEOUT_MS = 10 * 60 * 1000;
export const DEFAULT_ABORT_GRACE_MS = 5_000;
export const DEFAULT_TERM_GRACE_MS = 2_000;
// Brief settle delay after agent_end in case Pi immediately begins auto-retry or compaction.
export const DEFAULT_SETTLE_GRACE_MS = 50;
export const DEFAULT_CMD_TIMEOUT_MS = 30_000;
export const MAX_HELPER_OUTPUT_BYTES = 256 * 1024;
export const DEFAULT_MAX_CONCURRENCY = 4;
export const MAX_CONCURRENCY_LIMIT = 16;
// Maximum nesting depth: driver (0) -> ticket worker (1) -> Step-4 review worker (2).
export const MAX_SUBAGENT_DEPTH = 2;
export const MIN_CLAIM_TTL_MINUTES = 5;
export const MAX_CLAIM_TTL_MINUTES = 480;

export const REPO_SLUG_RE = /^[A-Za-z0-9_][A-Za-z0-9._-]*\/[A-Za-z0-9_][A-Za-z0-9._-]*$/;
export const HANDLE_RE = /^[a-z0-9][a-z0-9._-]{0,63}$/;
// Matches tools/ticket/ownership.py ACTOR_RE (max 96 chars).
export const ACTOR_RE = /^[a-z0-9][a-z0-9._@/-]{0,95}$/;
export const REF_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$/;
const RATCHET_LINE_RE = /^\s*(?:[-*]\s*)?(ratchet-candidate:[^\n]+|ratchet:\s*none[^\n]*)$/gim;

const TIER_THINKING_MAP = Object.freeze(
  Object.assign(Object.create(null), {
    small: 'low',
    standard: 'medium',
    operational: 'medium',
    research: 'high',
  }),
);

export const REVIEW_LANES = Object.freeze([
  Object.freeze({
    id: 'correctness',
    filename: '01-correctness.md',
    title: 'Correctness',
    focus: 'Audit bugs, edge cases, race conditions, error handling (RULE-025), and security/invariant violations.',
  }),
  Object.freeze({
    id: 'spec-standards',
    filename: '02-spec-standards.md',
    title: 'Spec & standards',
    focus: 'Run code-review against the ticket requirements, plan invariants, and repo standards (CLAUDE.md / AGENTS.md).',
  }),
  Object.freeze({
    id: 'smallest-fix',
    filename: '03-smallest-fix.md',
    title: 'Smallest fix',
    focus: 'Run ponytail-review: verify every line is needed, no over-engineering or unrequested abstractions, and risky paths are tested.',
  }),
  Object.freeze({
    id: 'blast-radius',
    filename: '04-blast-radius.md',
    title: 'Blast radius',
    focus: 'Verify callers, real data, live state, backward compatibility, and non-Pi portability (ticket-runbook golden rule 3).',
  }),
]);

export const REVIEW_LANE_BY_ID = Object.freeze(
  Object.assign(
    Object.create(null),
    Object.fromEntries(REVIEW_LANES.map((lane) => [lane.id, lane])),
  ),
);

// Matches scripts/lib/git_guard.py BRANCH_HANDLE parsing (supports optional `export ` and inline `# comment`).
export function parseBranchHandleLine(rawLine) {
  const line = rawLine.trim();
  if (!line || line.startsWith('#')) return null;
  const match = /^(?:export\s+)?BRANCH_HANDLE\s*=\s*(.+)$/.exec(line);
  if (!match) return null;
  let value = match[1].trim();
  if (value.startsWith('"') || value.startsWith("'")) {
    const quote = value[0];
    const endIdx = value.indexOf(quote, 1);
    value = endIdx > 0 ? value.slice(1, endIdx) : value.slice(1);
  } else {
    const commentIdx = value.indexOf('#');
    if (commentIdx >= 0) value = value.slice(0, commentIdx);
  }
  const clean = value.trim().toLowerCase();
  return HANDLE_RE.test(clean) && !clean.includes('..') ? clean : null;
}

export function validateActorId(actor, label) {
  const clean = actor.trim().toLowerCase();
  if (!ACTOR_RE.test(clean) || clean.includes('..')) {
    throw new SubagentError('INVALID_INPUT', `invalid ${label} actor id '${actor}'`);
  }
  return clean;
}

export function validateRepoSlug(repo) {
  if (repo === undefined) return undefined;
  const trimmed = repo.trim();
  if (!trimmed) return undefined;
  if (!REPO_SLUG_RE.test(trimmed) || trimmed.includes('..')) {
    throw new SubagentError('INVALID_INPUT', `invalid repo slug '${repo}' (expected owner/repo)`);
  }
  return trimmed;
}

export function validateRefName(ref, label) {
  if (ref === undefined) return undefined;
  const trimmed = ref.trim();
  if (!trimmed) return undefined;
  if (!REF_NAME_RE.test(trimmed) || trimmed.includes('..') || trimmed.startsWith('-')) {
    throw new SubagentError('INVALID_INPUT', `invalid ${label} '${ref}'`);
  }
  return trimmed;
}

export function validatePositiveMs(value, fallback, label) {
  if (value === undefined) return fallback;
  if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < 1 || value > MAX_TIMEOUT_MS) {
    throw new SubagentError('INVALID_INPUT', `${label} must be an integer in 1..${MAX_TIMEOUT_MS}, got ${String(value)}`);
  }
  return value;
}

export function validateModelName(model) {
  if (model === undefined) return undefined;
  const trimmed = model.trim();
  if (!trimmed) return undefined;
  if (CONTROL_OR_BIDI_RE.test(trimmed) || trimmed.startsWith('-')) {
    throw new SubagentError('INVALID_INPUT', `invalid model '${model}'`);
  }
  return trimmed;
}

export function validateTtlMinutes(ttl) {
  if (ttl === undefined) return undefined;
  if (
    typeof ttl !== 'number' ||
    !Number.isSafeInteger(ttl) ||
    ttl < MIN_CLAIM_TTL_MINUTES ||
    ttl > MAX_CLAIM_TTL_MINUTES
  ) {
    throw new SubagentError(
      'INVALID_INPUT',
      `ttlMinutes must be an integer in ${MIN_CLAIM_TTL_MINUTES}..${MAX_CLAIM_TTL_MINUTES}, got ${String(ttl)}`,
    );
  }
  return ttl;
}

export function validateSingleLine(value, label) {
  if (value === undefined) return undefined;
  if (value.trim().length === 0 || value.includes('\n') || value.includes('\r') || CONTROL_OR_BIDI_RE.test(value)) {
    throw new SubagentError('INVALID_INPUT', `${label} must be a non-empty single-line string`);
  }
  return value.trim();
}

export function validateIssueNumber(issue) {
  if (typeof issue !== 'number' || !Number.isSafeInteger(issue) || issue <= 0) {
    throw new SubagentError('INVALID_INPUT', `issue must be a positive integer, got ${String(issue)}`);
  }
  return issue;
}

export function sanitizeSlug(raw) {
  if (typeof raw !== 'string') {
    throw new SubagentError('INVALID_INPUT', 'slug must be a non-empty string');
  }
  if (CONTROL_OR_BIDI_RE.test(raw) || raw.includes('..') || raw.includes('/') || raw.includes('\\')) {
    throw new SubagentError('INVALID_INPUT', `invalid slug '${raw}'`);
  }
  const slug = raw
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9-]+/g, '-')
    .replace(/-+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 64);
  if (!slug) {
    throw new SubagentError('INVALID_INPUT', `slug '${raw}' normalized to empty string`);
  }
  return slug;
}

export function asStringArray(value, fieldName) {
  if (!Array.isArray(value) || !value.every((v) => typeof v === 'string')) {
    throw new SubagentError('INVALID_INPUT', `${fieldName} must be an array of strings`);
  }
  return value;
}

export function mapTierToThinking(tier) {
  if (typeof tier !== 'string') {
    throw new SubagentError('INVALID_INPUT', `tier must be a string, got ${typeof tier}`);
  }
  const key = tier.trim().toLowerCase();
  const mapped = TIER_THINKING_MAP[key];
  if (!mapped) {
    throw new SubagentError(
      'INVALID_INPUT',
      `unsupported tier '${tier}' (expected Small, Standard, Operational, or Research)`,
    );
  }
  return mapped;
}

export function normalizeOwnedFile(rawPath, repoRoot) {
  if (typeof rawPath !== 'string') {
    throw new SubagentError('INVALID_INPUT', 'owned file path must be a string');
  }
  const trimmed = rawPath.trim();
  if (!trimmed || CONTROL_OR_BIDI_RE.test(trimmed)) {
    throw new SubagentError('INVALID_INPUT', `invalid owned file path '${rawPath}'`);
  }
  if (trimmed === '*') {
    return '*';
  }

  const slashified = trimmed.replaceAll('\\', '/');
  let relativeCandidate = slashified;
  if (path.posix.isAbsolute(slashified)) {
    if (!repoRoot) {
      throw new SubagentError(
        'INVALID_INPUT',
        `owned file path '${rawPath}' must be repo-relative (absolute path rejected)`,
      );
    }
    const normRoot = path.posix.normalize(repoRoot.replaceAll('\\', '/'));
    const rel = path.posix.relative(normRoot, path.posix.normalize(slashified));
    if (!rel || rel === '.' || rel === '..' || rel.startsWith('../') || path.posix.isAbsolute(rel)) {
      throw new SubagentError(
        'INVALID_INPUT',
        `owned file path '${rawPath}' escapes repo root '${repoRoot}'`,
      );
    }
    relativeCandidate = rel;
  }

  const normalized = path.posix.normalize(relativeCandidate).replace(/^\.\//, '').replace(/\/+$/, '');
  if (!normalized || normalized === '.' || normalized === '..' || normalized.startsWith('../')) {
    throw new SubagentError(
      'INVALID_INPUT',
      `owned file path '${rawPath}' cannot escape repo root`,
    );
  }
  return normalized;
}

export function normalizeOwnedFileList(files, repoRoot) {
  const seen = new Set();
  const out = [];
  for (const file of files) {
    const norm = normalizeOwnedFile(file, repoRoot);
    if (!seen.has(norm)) {
      seen.add(norm);
      out.push(norm);
    }
  }
  return out;
}

export function effectiveOwnedFiles(ownedFiles, repoRoot) {
  const normalized = normalizeOwnedFileList(ownedFiles, repoRoot);
  // Undeclared empty ownedFiles behaves as exclusive wildcard so it never races parallel worktrees.
  return normalized.length === 0 ? ['*'] : normalized;
}

export function hasFileCollision(filesA, filesB, repoRoot) {
  const normA = normalizeOwnedFileList(filesA, repoRoot);
  const normB = normalizeOwnedFileList(filesB, repoRoot);
  if (normA.length === 0 || normB.length === 0) {
    return [];
  }

  const collisions = new Set();
  for (const a of normA) {
    for (const b of normB) {
      if (a === '*' || b === '*') {
        collisions.add(a === '*' ? b : a);
        continue;
      }
      const aLow = a.toLowerCase();
      const bLow = b.toLowerCase();
      if (aLow === bLow) {
        collisions.add(a);
      } else if (aLow.startsWith(`${bLow}/`)) {
        collisions.add(a);
      } else if (bLow.startsWith(`${aLow}/`)) {
        collisions.add(b);
      }
    }
  }
  return [...collisions].sort();
}

export function selectDispatchableTickets(
  candidates,
  activeSlots,
  maxConcurrency = DEFAULT_MAX_CONCURRENCY,
  repoRoot,
) {
  if (!Number.isSafeInteger(maxConcurrency) || maxConcurrency <= 0 || maxConcurrency > MAX_CONCURRENCY_LIMIT) {
    throw new SubagentError(
      'INVALID_INPUT',
      `maxConcurrency must be an integer in 1..${MAX_CONCURRENCY_LIMIT}, got ${String(maxConcurrency)}`,
    );
  }

  const seenIssues = new Set(activeSlots.map((slot) => slot.issue));
  const reservedSlots = activeSlots.map((slot) => ({
    issue: slot.issue,
    files: effectiveOwnedFiles(slot.ownedFiles, repoRoot),
  }));

  const sorted = [...candidates].sort((a, b) => a.issue - b.issue);
  const selected = [];
  const held = [];
  const blocked = [];

  for (const candidate of sorted) {
    if (seenIssues.has(candidate.issue)) {
      continue;
    }
    seenIssues.add(candidate.issue);
    if (candidate.blockers && candidate.blockers.length > 0) {
      blocked.push({ issue: candidate.issue, blockers: [...candidate.blockers] });
      continue;
    }

    const candidateFiles = effectiveOwnedFiles(candidate.ownedFiles, repoRoot);
    const collidingIssues = [];
    const collidingFilesSet = new Set();
    for (const slot of reservedSlots) {
      const overlaps = hasFileCollision(candidateFiles, slot.files, repoRoot);
      if (overlaps.length > 0) {
        collidingIssues.push(slot.issue);
        for (const overlap of overlaps) {
          collidingFilesSet.add(overlap);
        }
      }
    }

    if (collidingIssues.length > 0) {
      held.push({
        issue: candidate.issue,
        reason: 'file_collision',
        collidingWithIssues: collidingIssues.sort((a, b) => a - b),
        collidingFiles: [...collidingFilesSet].sort(),
      });
      continue;
    }

    if (activeSlots.length + selected.length >= maxConcurrency) {
      held.push({
        issue: candidate.issue,
        reason: 'concurrency_limit',
        collidingWithIssues: [],
        collidingFiles: [],
      });
      continue;
    }

    selected.push(candidate);
    reservedSlots.push({ issue: candidate.issue, files: candidateFiles });
  }

  return { selected, held, blocked };
}

export function parseOwnedFilesFromIssueBody(body, logErr) {
  const lines = body.replace(/\r\n/g, '\n').split('\n');
  let inOwnedSection = false;
  const files = [];

  for (const rawLine of lines) {
    const headingMatch = /^#{1,3}\s+(.+?)\s*$/.exec(rawLine);
    if (headingMatch) {
      const heading = headingMatch[1].trim().toLowerCase();
      if (heading === 'owned files' || heading === 'owned file set') {
        inOwnedSection = true;
        continue;
      }
      if (inOwnedSection) {
        break;
      }
      continue;
    }
    if (!inOwnedSection) continue;

    const bulletMatch = /^\s*(?:[-*•]|\d+\.)\s+(.+)$/.exec(rawLine);
    if (!bulletMatch) continue;
    const item = bulletMatch[1].trim();
    const backtickMatch = /`([^`]+)`/.exec(item);
    const candidate = (backtickMatch ? backtickMatch[1] : item.split(/\s+/)[0]).trim();
    if (!candidate) continue;
    try {
      files.push(normalizeOwnedFile(candidate));
    } catch (error) {
      if (logErr) {
        logErr(`ignoring unparseable owned-file line '${item}'`, error);
      } else {
        const detail = error instanceof Error ? error.message : String(error);
        process.stderr.write(`owo-subagent: ignoring unparseable owned-file line '${item}': ${detail}\n`);
      }
    }
  }
  return normalizeOwnedFileList(files);
}

export function extractRatchetCandidates(markdown) {
  const found = [];
  let match;
  RATCHET_LINE_RE.lastIndex = 0;
  while ((match = RATCHET_LINE_RE.exec(markdown)) !== null) {
    const line = match[1].trim();
    if (line && !found.includes(line)) {
      found.push(line);
    }
  }
  return found;
}

export function parseDriveCommandArgs(rawArgs) {
  const tokens =
    typeof rawArgs === 'string'
      ? rawArgs
          .trim()
          .split(/\s+/)
          .filter((tok) => tok.length > 0)
      : [];

  let repo;
  let maxConcurrency = DEFAULT_MAX_CONCURRENCY;
  let dryRun = false;
  let includeOthers = false;
  let timeoutMs = DEFAULT_WORKER_TIMEOUT_MS;

  for (let i = 0; i < tokens.length; i += 1) {
    const tok = tokens[i];
    if (tok === '--dry-run') {
      dryRun = true;
    } else if (tok === '--include-others') {
      includeOthers = true;
    } else if (tok === '--repo') {
      const next = tokens[i + 1];
      if (!next) return { ok: false, error: '--repo requires an owner/repo value' };
      try {
        repo = validateRepoSlug(next);
      } catch (error) {
        return { ok: false, error: error instanceof Error ? error.message : String(error) };
      }
      i += 1;
    } else if (tok === '--max-concurrency') {
      const next = tokens[i + 1];
      const parsed = next ? Number(next) : NaN;
      if (!Number.isSafeInteger(parsed) || parsed < 1 || parsed > MAX_CONCURRENCY_LIMIT) {
        return {
          ok: false,
          error: `--max-concurrency must be an integer in 1..${MAX_CONCURRENCY_LIMIT}`,
        };
      }
      maxConcurrency = parsed;
      i += 1;
    } else if (tok === '--timeout-ms') {
      const next = tokens[i + 1];
      const parsed = next ? Number(next) : NaN;
      if (!Number.isSafeInteger(parsed) || parsed < 100 || parsed > MAX_TIMEOUT_MS) {
        return { ok: false, error: `--timeout-ms must be an integer in 100..${MAX_TIMEOUT_MS}` };
      }
      timeoutMs = parsed;
      i += 1;
    } else {
      return {
        ok: false,
        error: `unsupported option '${tok}' (allowed: --repo, --max-concurrency, --dry-run, --include-others, --timeout-ms)`,
      };
    }
  }

  return { ok: true, repo, maxConcurrency, dryRun, includeOthers, timeoutMs };
}

export function extractMessageText(message) {
  if (!message || typeof message !== 'object' || Array.isArray(message)) return '';
  const content = message.content;
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) return '';
  const parts = [];
  for (const block of content) {
    if (typeof block === 'string') {
      parts.push(block);
    } else if (block && typeof block === 'object' && !Array.isArray(block)) {
      if (block.type === 'text' && typeof block.text === 'string') {
        parts.push(block.text);
      }
    }
  }
  return parts.join('');
}

export function buildTicketWorkerPrompt(params) {
  const siblingLines =
    params.siblings.length === 0
      ? '- None.'
      : params.siblings
          .map(
            (s) =>
              `- #${s.issue} (branch: ${s.branch ?? 'unknown'}, owned: ${s.ownedFiles.join(', ') || '*'})`,
          )
          .join('\n');

  return [
    `Execute ticket #${params.issue} (${params.slug}) following skills/ticket-runbook/SKILL.md up to Mode 2 PR-ready handoff.`,
    `Tier: ${params.tier}`,
    params.repo ? `Repository: ${params.repo}` : '',
    `Worktree: ${params.worktreePath}`,
    `Branch: ${params.branch}`,
    `Scratch directory: ${params.scratchDir}`,
    `Actor ID: ${params.workerActor} (driver: ${params.driverActor}) — claim is already held; pass --actor ${params.workerActor} to ticket.sh tick/step/verify.`,
    `Owned files: ${params.ownedFiles.join(', ') || '(exclusive lock)'}`,
    'Active sibling agents (do not touch their branches or files, RULE-034):',
    siblingLines,
    `Stop at Mode 2 PR-ready (PR open with Refs #${params.issue}, step 4 reviews and step 6 tests green) and report status, PR URL, branch, and test summary.`,
  ]
    .filter((line) => line.length > 0)
    .join('\n');
}

export function buildReviewPrompt(params) {
  return [
    `Step-4 Independent Diff Review for ticket #${params.issue} (${params.slug})`,
    `Review lane: ${params.lane.id} (${params.lane.title})`,
    `Focus: ${params.lane.focus}`,
    `Diff base: ${params.baseRef}`,
    params.planSummary ? `Plan summary: ${params.planSummary}` : '',
    'Constraints:',
    '- Read-only review: do NOT modify tracked files, commit, or push.',
    '- Inspect git diff against the diff base and read connected callers/tests.',
    '- For every catch, emit a line starting with `ratchet-candidate: <mistake class> -> <proposed lint/hook/API check>` (or `ratchet: none (<reason>)`).',
    '- End with a concise verdict (`APPROVE` or `CHANGES_REQUESTED`) and numbered findings.',
  ]
    .filter((line) => line.length > 0)
    .join('\n');
}

export function compactDispatchSummary(result) {
  const summary = {
    ok: result.ok,
    status: result.status,
    issue: result.issue,
  };
  if (result.code) summary.code = result.code;
  if (result.branch) summary.branch = result.branch;
  if (result.worktreePath) summary.worktreePath = result.worktreePath;
  if (result.scratchDir) summary.scratchDir = result.scratchDir;
  if (result.thinking) summary.thinking = result.thinking;
  if (result.workerActor) summary.workerActor = result.workerActor;
  if (result.driverActor) summary.driverActor = result.driverActor;
  if (result.handoff) summary.handoff = { ok: result.handoff.ok, epoch: result.handoff.epoch };
  if (result.collidingWithIssues) summary.collidingWithIssues = result.collidingWithIssues;
  if (result.collidingFiles) summary.collidingFiles = result.collidingFiles;
  if (result.error) summary.error = result.error;
  if (result.rpc) {
    // Omit raw rpc.messages array to keep driver context clean (RULE-052).
    const trimmedText =
      Buffer.byteLength(result.rpc.finalText, 'utf8') > MAX_TOOL_TEXT_BYTES
        ? `${result.rpc.finalText.slice(0, MAX_TOOL_TEXT_BYTES)}...(truncated)`
        : result.rpc.finalText;
    summary.rpc = {
      ok: result.rpc.ok,
      status: result.rpc.status,
      durationMs: result.rpc.durationMs,
      eventsCount: result.rpc.eventsCount,
      exitCode: result.rpc.exitCode,
      escalatedSignal: result.rpc.escalatedSignal,
      abortSent: result.rpc.abortSent,
      finalText: trimmedText,
      error: result.rpc.error,
    };
  }
  return summary;
}

// Strict 0x0A (LF) byte-level JSONL frame decoder.
// Never uses node:readline because readline splits on U+2028/U+2029 inside JSON strings.
export class LfJsonlDecoder {
  constructor(maxLineBytes = MAX_RPC_LINE_BYTES) {
    this.remainder = Buffer.alloc(0);
    this.oversizedDiscard = false;
    this.maxLineBytes = maxLineBytes;
  }

  push(chunk) {
    if (chunk.length === 0) return [];
    const results = [];
    let start = 0;

    while (start < chunk.length) {
      const nlIndex = chunk.indexOf(0x0a, start);
      if (nlIndex === -1) {
        const tail = chunk.subarray(start);
        if (this.oversizedDiscard) {
          return results;
        }
        if (this.remainder.length + tail.length > this.maxLineBytes) {
          this.remainder = Buffer.alloc(0);
          this.oversizedDiscard = true;
          results.push({
            ok: false,
            error: `RPC JSONL frame exceeded ${this.maxLineBytes} byte cap`,
            raw: '',
          });
          return results;
        }
        this.remainder = this.remainder.length === 0 ? Buffer.from(tail) : Buffer.concat([this.remainder, tail]);
        return results;
      }

      const slice = chunk.subarray(start, nlIndex);
      start = nlIndex + 1;

      if (this.oversizedDiscard) {
        this.oversizedDiscard = false;
        this.remainder = Buffer.alloc(0);
        continue;
      }

      if (this.remainder.length + slice.length > this.maxLineBytes) {
        this.remainder = Buffer.alloc(0);
        results.push({
          ok: false,
          error: `RPC JSONL frame exceeded ${this.maxLineBytes} byte cap`,
          raw: '',
        });
        continue;
      }

      const frame = this.remainder.length === 0 ? slice : Buffer.concat([this.remainder, slice]);
      this.remainder = Buffer.alloc(0);
      const parsed = this.decodeFrame(frame);
      if (parsed) {
        results.push(parsed);
      }
    }

    return results;
  }

  flush() {
    if (this.oversizedDiscard) {
      this.oversizedDiscard = false;
      this.remainder = Buffer.alloc(0);
      return [];
    }
    if (this.remainder.length === 0) return [];
    const frame = this.remainder;
    this.remainder = Buffer.alloc(0);
    const parsed = this.decodeFrame(frame);
    return parsed ? [parsed] : [];
  }

  decodeFrame(rawFrame) {
    const trimmedFrame =
      rawFrame.length > 0 && rawFrame[rawFrame.length - 1] === 0x0d
        ? rawFrame.subarray(0, rawFrame.length - 1)
        : rawFrame;
    if (trimmedFrame.length === 0) return null;

    const text = trimmedFrame.toString('utf8');
    if (text.trim().length === 0) return null;

    try {
      const parsed = JSON.parse(text);
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
        return { ok: false, error: 'RPC JSONL line must be a JSON object', raw: text.slice(0, 256) };
      }
      return { ok: true, value: parsed };
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      return { ok: false, error: `malformed RPC JSONL: ${detail}`, raw: text.slice(0, 256) };
    }
  }
}
