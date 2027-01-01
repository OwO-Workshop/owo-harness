// Pure scheduling, input validation, collision gating, issue/arg parsing, prompt builders,
// and strict 0x0A byte-level JSONL framing core for .pi/extensions/owo-subagent.ts.
// Contains zero filesystem, subprocess, stdio, or network I/O.

import path from 'node:path';
import { CONTROL_OR_BIDI_RE } from './runtime-helpers.mjs';

/** Typed domain error carrying a stable `SubagentErrorCode` (PROG-069) and optional ES `cause`. */
export class SubagentError extends Error {
  constructor(code, message, options) {
    super(message, options);
    this.name = 'SubagentError';
    this.code = code;
  }
}

/** Maximum single JSONL RPC frame size (4 MiB) before discarding and reporting a protocol error. */
export const MAX_RPC_LINE_BYTES = 4 * 1024 * 1024;
/** Maximum assistant/tool messages buffered per RPC session to bound driver memory. */
export const MAX_CAPTURED_MESSAGES = 128;
/** Maximum protocol errors accumulated per RPC session. */
export const MAX_PROTOCOL_ERRORS = 32;
/** Maximum UTF-8 byte length of `rpc.finalText` returned in compact tool summaries (RULE-052). */
const MAX_TOOL_TEXT_BYTES = 16 * 1024;
/** Node timers clamp values above signed 32-bit max to 1ms, so enforce <= 2^31-1. */
const MAX_TIMEOUT_MS = 2_147_483_647;
/** Default wall-clock timeout (30 min) for a ticket worker RPC session. */
export const DEFAULT_WORKER_TIMEOUT_MS = 30 * 60 * 1000;
/** Default wall-clock timeout (10 min) for each Step-4 review lane RPC session. */
export const DEFAULT_REVIEW_TIMEOUT_MS = 10 * 60 * 1000;
/** Grace window (5 s) after sending RPC `abort` before escalating to `SIGTERM`. */
export const DEFAULT_ABORT_GRACE_MS = 5_000;
/** Grace window (2 s) after `SIGTERM` before escalating to `SIGKILL`. */
export const DEFAULT_TERM_GRACE_MS = 2_000;
/** Brief settle delay (50 ms) after `agent_end` in case Pi immediately begins auto-retry or compaction. */
export const DEFAULT_SETTLE_GRACE_MS = 50;
/** Default timeout (30 s) for short helper commands (`git`, `gh`, `ticket.sh`). */
export const DEFAULT_CMD_TIMEOUT_MS = 30_000;
/** Maximum buffered bytes (256 KiB) for helper command stdout/stderr captures. */
export const MAX_HELPER_OUTPUT_BYTES = 256 * 1024;
/** Default parallel worker concurrency for `/owo-drive`. */
export const DEFAULT_MAX_CONCURRENCY = 4;
/** Hard upper bound on concurrent Pi workers to protect host CPU/memory and GitHub rate limits. */
export const MAX_CONCURRENCY_LIMIT = 16;
/** Maximum nesting depth: driver (0) -> ticket worker (1) -> Step-4 review worker (2). */
export const MAX_SUBAGENT_DEPTH = 2;
/** Minimum ticket lease TTL (minutes) accepted by `tools/ticket/ownership.py`. */
const MIN_CLAIM_TTL_MINUTES = 5;
/** Maximum ticket lease TTL (minutes) accepted by `tools/ticket/ownership.py`. */
const MAX_CLAIM_TTL_MINUTES = 480;
/** Maximum length of a sanitized branch/worktree/scratchpad slug. */
const MAX_SLUG_LENGTH = 64;
/** Minimum `/owo-drive --timeout-ms` accepted on the command line (ms). */
const MIN_DRIVE_TIMEOUT_MS = 100;
/** Maximum raw frame preview chars retained in malformed JSONL error objects. */
const MAX_PROTOCOL_RAW_PREVIEW = 256;

/** GitHub `owner/repo` slug pattern matching `tools/ticket/ticket.sh`. */
const REPO_SLUG_RE = /^[A-Za-z0-9_][A-Za-z0-9._-]*\/[A-Za-z0-9_][A-Za-z0-9._-]*$/;
/** Valid `BRANCH_HANDLE` prefix pattern (`RULE-033`, max 64 chars). */
export const HANDLE_RE = /^[a-z0-9][a-z0-9._-]{0,63}$/;
/** Valid claim actor ID pattern matching `tools/ticket/ownership.py` `ACTOR_RE` (max 96 chars). */
const ACTOR_RE = /^[a-z0-9][a-z0-9._@/-]{0,95}$/;
/** Valid git ref/branch name pattern (no leading `-`, max 128 chars). */
const REF_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$/;
/** Matches `ratchet-candidate:` and `ratchet: none` lines emitted in Step-4 review reports. */
const RATCHET_LINE_RE = /^\s*(?:[-*]\s*)?(ratchet-candidate:[^\n]+|ratchet:\s*none[^\n]*)$/gim;

/** Maps lowercase ticket runbook tiers to Pi `--thinking` reasoning levels. */
const TIER_THINKING_MAP = Object.freeze(
  Object.assign(Object.create(null), {
    small: 'low',
    standard: 'medium',
    operational: 'medium',
    research: 'high',
  }),
);

/** The four canonical Step-4 independent review lanes (ticket-runbook Standard tier). */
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

/** Null-prototype lookup table indexing `REVIEW_LANES` by lane ID. */
export const REVIEW_LANE_BY_ID = Object.freeze(
  Object.assign(
    Object.create(null),
    Object.fromEntries(REVIEW_LANES.map((lane) => [lane.id, lane])),
  ),
);

/** Parses one `machine.env` line matching `scripts/lib/git_guard.py` `BRANCH_HANDLE` syntax (optional `export ` and inline `#`). */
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

/** Normalizes and validates an actor ID against `ACTOR_RE`, rejecting traversal (`..`). */
export function validateActorId(actor, label) {
  const clean = actor.trim().toLowerCase();
  if (!ACTOR_RE.test(clean) || clean.includes('..')) {
    throw new SubagentError('INVALID_INPUT', `invalid ${label} actor id '${actor}'`);
  }
  return clean;
}

/** Validates an optional `owner/repo` slug, returning `undefined` when omitted or blank. */
export function validateRepoSlug(repo) {
  if (repo === undefined) return undefined;
  const trimmed = repo.trim();
  if (!trimmed) return undefined;
  if (!REPO_SLUG_RE.test(trimmed) || trimmed.includes('..')) {
    throw new SubagentError('INVALID_INPUT', `invalid repo slug '${repo}' (expected owner/repo)`);
  }
  return trimmed;
}

/** Validates an optional git branch/ref name, rejecting traversal (`..`) and leading `-`. */
export function validateRefName(ref, label) {
  if (ref === undefined) return undefined;
  const trimmed = ref.trim();
  if (!trimmed) return undefined;
  if (!REF_NAME_RE.test(trimmed) || trimmed.includes('..') || trimmed.startsWith('-')) {
    throw new SubagentError('INVALID_INPUT', `invalid ${label} '${ref}'`);
  }
  return trimmed;
}

/** Validates a positive millisecond duration in `1..MAX_TIMEOUT_MS`, defaulting to `fallback` when undefined. */
export function validatePositiveMs(value, fallback, label) {
  if (value === undefined) return fallback;
  if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < 1 || value > MAX_TIMEOUT_MS) {
    throw new SubagentError('INVALID_INPUT', `${label} must be an integer in 1..${MAX_TIMEOUT_MS}, got ${String(value)}`);
  }
  return value;
}

/** Validates an optional Pi `--model` flag value, rejecting control/bidi chars and leading `-`. */
export function validateModelName(model) {
  if (model === undefined) return undefined;
  const trimmed = model.trim();
  if (!trimmed) return undefined;
  if (CONTROL_OR_BIDI_RE.test(trimmed) || trimmed.startsWith('-')) {
    throw new SubagentError('INVALID_INPUT', `invalid model '${model}'`);
  }
  return trimmed;
}

/** Validates an optional claim TTL in `MIN_CLAIM_TTL_MINUTES..MAX_CLAIM_TTL_MINUTES`. */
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

/** Validates an optional non-empty single-line string free of newlines and control/bidi chars. */
export function validateSingleLine(value, label) {
  if (value === undefined) return undefined;
  if (value.trim().length === 0 || value.includes('\n') || value.includes('\r') || CONTROL_OR_BIDI_RE.test(value)) {
    throw new SubagentError('INVALID_INPUT', `${label} must be a non-empty single-line string`);
  }
  return value.trim();
}

/** Validates that `issue` is a positive safe integer. */
export function validateIssueNumber(issue) {
  if (typeof issue !== 'number' || !Number.isSafeInteger(issue) || issue <= 0) {
    throw new SubagentError('INVALID_INPUT', `issue must be a positive integer, got ${String(issue)}`);
  }
  return issue;
}

/** Normalizes a ticket slug to kebab-case (`<= MAX_SLUG_LENGTH` chars), rejecting path separators, `..`, and controls. */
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
    .slice(0, MAX_SLUG_LENGTH);
  if (!slug) {
    throw new SubagentError('INVALID_INPUT', `slug '${raw}' normalized to empty string`);
  }
  return slug;
}

/** Validates that `value` is an array of strings, throwing `SubagentError('INVALID_INPUT')` otherwise. */
export function asStringArray(value, fieldName) {
  if (!Array.isArray(value) || !value.every((v) => typeof v === 'string')) {
    throw new SubagentError('INVALID_INPUT', `${fieldName} must be an array of strings`);
  }
  return value;
}

/** Maps a ticket tier (`Small`, `Standard`, `Operational`, `Research`) to Pi `--thinking`, failing closed on unknown tiers. */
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

/** Normalizes an owned path to a repo-relative POSIX path, rejecting `..` escapes and uncontained absolutes. */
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

/** Normalizes and deduplicates a list of owned file paths preserving first-seen order. */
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

/** Returns normalized owned files, substituting exclusive wildcard `['*']` when undeclared/empty. */
export function effectiveOwnedFiles(ownedFiles, repoRoot) {
  const normalized = normalizeOwnedFileList(ownedFiles, repoRoot);
  // Undeclared empty ownedFiles behaves as exclusive wildcard so it never races parallel worktrees.
  return normalized.length === 0 ? ['*'] : normalized;
}

/** Returns sorted overlapping paths between two owned-file sets (exact, directory-prefix, case-insensitive, or wildcard). */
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

/** Computes sorted colliding active issue numbers and colliding files for a candidate against `activeSlots`. */
export function findActiveCollisions(issue, candidateFiles, activeSlots, repoRoot) {
  const collidingIssues = [];
  const collidingFilesSet = new Set();
  for (const slot of activeSlots) {
    if (slot.issue === issue) {
      collidingIssues.push(issue);
      collidingFilesSet.add('*');
      continue;
    }
    const slotFiles = slot.files ?? effectiveOwnedFiles(slot.ownedFiles, repoRoot);
    const overlaps = hasFileCollision(candidateFiles, slotFiles, repoRoot);
    if (overlaps.length > 0) {
      collidingIssues.push(slot.issue);
      for (const overlap of overlaps) {
        collidingFilesSet.add(overlap);
      }
    }
  }
  return {
    collidingWithIssues: collidingIssues.sort((a, b) => a - b),
    collidingFiles: [...collidingFilesSet].sort(),
  };
}

/**
 * Deterministically partitions candidate tickets into `{ selected, held, blocked }` under `RULE-053`:
 * sorts by ascending issue number, deduplicates IDs, gates blockers, enforces exact/prefix file collisions,
 * and caps concurrency at `maxConcurrency`.
 */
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
    const { collidingWithIssues, collidingFiles } = findActiveCollisions(
      candidate.issue,
      candidateFiles,
      reservedSlots,
      repoRoot,
    );

    if (collidingWithIssues.length > 0) {
      held.push({
        issue: candidate.issue,
        reason: 'file_collision',
        collidingWithIssues,
        collidingFiles,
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

/** Extracts normalized repo-relative paths from a markdown `## Owned Files` / `## Owned File Set` section. */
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
      }
    }
  }
  return normalizeOwnedFileList(files);
}

/** Extracts deduplicated `ratchet-candidate:` and `ratchet: none` lines from Step-4 review markdown. */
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

/** Compact 20-cell drive progress bar width. */
const DRIVE_BAR_CELLS = 20;
/** Stable largest-remainder bucket order for the 4-state drive bar. */
const DRIVE_BAR_BUCKETS = Object.freeze(['closed', 'active', 'needsAttention', 'hopper']);
/** Single-codepoint colored square glyphs for Closed / Active / Needs Attention / Hopper. */
const DRIVE_BAR_GLYPHS = Object.freeze({
  closed: '🟩',
  active: '🟦',
  needsAttention: '🟨',
  hopper: '⬜',
});
/** Wrap-safe (~50-col) top divider rule for the clean-slate progress block. */
const DRIVE_BAR_TOP_RULE = '━━━━━━━━━━━━━━ Clean Slate Progress ━━━━━━━━━━━━━━';
/** Wrap-safe (50-col) bottom divider rule matching `DRIVE_BAR_TOP_RULE`. */
const DRIVE_BAR_BOTTOM_RULE = '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━';
/** Default artifact title shown inside the ruled tracker block when `snapshot.artifactOpen` is provided. */
const DEFAULT_DRIVE_ARTIFACT_TITLE = 'Clean Slate Tracker';
/** Minutes per hour used to switch pace estimates from `~Xm` to `~Xhr` / `~X.Yhr`. */
const MINUTES_PER_HOUR = 60;

/** Returns a finite non-negative integer count, treating invalid values as 0. */
function driveCount(value) {
  return typeof value === 'number' && Number.isSafeInteger(value) && value > 0 ? value : 0;
}

/** Returns a trimmed single-line string free of control/bidi chars, `│`, and (by default) `%`, or `''`. */
function driveText(value, allowPercent = false) {
  if (typeof value !== 'string') return '';
  const trimmed = value.trim();
  if (!trimmed || CONTROL_OR_BIDI_RE.test(trimmed) || trimmed.includes('│')) return '';
  if (!allowPercent && trimmed.includes('%')) return '';
  return trimmed;
}

/** Returns a positive finite number, or `null` when absent or invalid. */
function positiveFiniteNumber(value) {
  return typeof value === 'number' && Number.isFinite(value) && value > 0 ? value : null;
}

/** Returns snapshot item arrays, treating missing values as empty lists. */
function driveItems(value) {
  return Array.isArray(value) ? value : [];
}

/** Formats a positive minute estimate as `~Xm`, `~Xhr`, or `~X.Yhr` with a 1-minute floor. */
function formatDriveDuration(minutes) {
  const roundedMinutes = Math.max(1, Math.round(minutes));
  if (roundedMinutes < MINUTES_PER_HOUR) {
    return `~${roundedMinutes}m`;
  }
  const tenths = Math.round((minutes / MINUTES_PER_HOUR) * 10);
  const hours = Number.isSafeInteger(tenths) && tenths % 10 === 0 ? String(tenths / 10) : (tenths / 10).toFixed(1);
  return `~${hours}hr`;
}

/** Computes an honest `Est Time:` label from counts and observed timing without fabricating estimates (VOICE-026). */
function formatDriveEstTime(counts, snapshot) {
  const automatedRemaining = counts.active + counts.hopper;
  const totalRemaining = automatedRemaining + counts.needsAttention;
  if (totalRemaining === 0) {
    return '0m (done)';
  }
  const explicit = driveText(snapshot.estTime);
  if (explicit) {
    return explicit;
  }
  if (automatedRemaining === 0) {
    return `waiting on human (${counts.needsAttention})`;
  }
  const avgMinutes = positiveFiniteNumber(snapshot.avgTicketMinutes);
  const elapsedMinutes = positiveFiniteNumber(snapshot.elapsedMinutes);
  const minutesPerTicket =
    avgMinutes ?? (elapsedMinutes !== null && counts.closed > 0 ? elapsedMinutes / counts.closed : null);
  if (minutesPerTicket === null) {
    return 'unknown';
  }
  const totalEstMinutes = minutesPerTicket * automatedRemaining;
  if (!Number.isFinite(totalEstMinutes)) {
    return 'unknown';
  }
  const estimate = formatDriveDuration(totalEstMinutes);
  return counts.needsAttention > 0 ? `${estimate} + human review` : estimate;
}

/** Renders one itemized progress bullet list. */
function formatDriveBucketLine(label, items, extra) {
  const rendered =
    items.length === 0
      ? 'none'
      : items
          .map((item) => {
            const id = typeof item?.id === 'string' && item.id.trim() ? item.id.trim() : '?';
            const note = typeof item?.note === 'string' && item.note.trim() ? item.note.trim() : '';
            return note ? `${id} (${note})` : id;
          })
          .join(', ');
  return `• ${label} (${items.length}): ${rendered}${extra ?? ''}`;
}

/**
 * Allocates exactly `totalCells` bar cells across the four drive buckets.
 * Uses largest-remainder rounding and guarantees `>= 1` cell for any non-zero
 * `active` or `needsAttention` count so those items stay visible.
 */
function allocateDriveProgressCells(counts, totalCells = DRIVE_BAR_CELLS) {
  const closed = driveCount(counts.closed);
  const active = driveCount(counts.active);
  const needsAttention = driveCount(counts.needsAttention);
  const hopper = driveCount(counts.hopper);
  const total = closed + active + needsAttention + hopper;
  const cells = { closed: 0, active: 0, needsAttention: 0, hopper: 0 };
  if (total === 0) {
    cells.hopper = totalCells;
    return cells;
  }

  const exact = {
    closed: (closed / total) * totalCells,
    active: (active / total) * totalCells,
    needsAttention: (needsAttention / total) * totalCells,
    hopper: (hopper / total) * totalCells,
  };
  for (const bucket of DRIVE_BAR_BUCKETS) {
    cells[bucket] = Math.floor(exact[bucket]);
  }
  let used = DRIVE_BAR_BUCKETS.reduce((sum, bucket) => sum + cells[bucket], 0);
  const remainders = DRIVE_BAR_BUCKETS.map((bucket, index) => ({
    bucket,
    remainder: exact[bucket] - cells[bucket],
    index,
  })).sort((a, b) => b.remainder - a.remainder || a.index - b.index);
  let cursor = 0;
  while (used < totalCells) {
    cells[remainders[cursor % remainders.length].bucket] += 1;
    used += 1;
    cursor += 1;
  }

  const rawCounts = { closed, active, needsAttention, hopper };
  for (const must of ['active', 'needsAttention']) {
    if (rawCounts[must] > 0 && cells[must] === 0) {
      const donor = DRIVE_BAR_BUCKETS.filter((bucket) => {
        if (bucket === must) return false;
        const reserved = (bucket === 'active' || bucket === 'needsAttention') && rawCounts[bucket] > 0 ? 1 : 0;
        return cells[bucket] > reserved;
      }).sort((a, b) => cells[b] - cells[a] || DRIVE_BAR_BUCKETS.indexOf(a) - DRIVE_BAR_BUCKETS.indexOf(b))[0];
      if (donor) {
        cells[donor] -= 1;
        cells[must] += 1;
      }
    }
  }
  return cells;
}

/**
 * Classifies a `ticket.sh survey` snapshot into Closed / Active / Needs Attention / Hopper.
 * Closed this run is start-snapshot keys missing from the current open survey.
 * Foreign claims and reassigned items stay open and are never counted closed.
 */
export function classifyDriveProgress(input) {
  const survey = input?.survey && typeof input.survey === 'object' && !Array.isArray(input.survey) ? input.survey : {};
  const startKeys = new Set(Array.isArray(input?.startKeys) ? input.startKeys : [...(input?.startKeys ?? [])]);
  const activeIssueNumbers = new Set(
    Array.isArray(input?.activeIssueNumbers) ? input.activeIssueNumbers : [...(input?.activeIssueNumbers ?? [])],
  );
  const login = typeof survey.login === 'string' ? survey.login : '';
  const openKeys = new Set();
  const closed = [];
  const active = [];
  const needsAttention = [];
  const hopper = [];

  const visit = (kind, rows) => {
    if (!Array.isArray(rows)) return;
    for (const row of rows) {
      if (!row || typeof row !== 'object' || Array.isArray(row)) continue;
      const num = row.number;
      if (!Number.isSafeInteger(num) || num <= 0) continue;
      const key = `${kind}:${num}`;
      openKeys.add(key);
      const id = kind === 'pr' ? `PR#${num}` : `#${num}`;
      const labels = Array.isArray(row.labels) ? row.labels.filter((label) => typeof label === 'string') : [];
      if (labels.includes('ready-for-human')) {
        needsAttention.push({ id, note: 'ready-for-human' });
        continue;
      }
      const claim = row.claim && typeof row.claim === 'object' && !Array.isArray(row.claim) ? row.claim : null;
      const liveClaim = Boolean(claim) && claim.expired !== true;
      const runbook = labels.find((label) => label.startsWith('runbook:'));
      const inSlot = kind === 'issue' && activeIssueNumbers.has(num);
      if (liveClaim || runbook || inSlot) {
        active.push({ id, note: runbook ?? (liveClaim ? 'active claim' : 'active') });
        continue;
      }
      const assignees = Array.isArray(row.assignees) ? row.assignees.filter((name) => typeof name === 'string') : [];
      const reassigned = Boolean(login) && assignees.some((name) => name !== login);
      hopper.push({
        id,
        note: reassigned ? 'reassigned; still counts, blocked' : row.blocked === true ? 'blocked' : 'queued',
      });
    }
  };

  visit('issue', survey.issues);
  visit('pr', survey.prs);

  for (const key of startKeys) {
    if (typeof key !== 'string' || openKeys.has(key)) continue;
    const match = /^(issue|pr):([1-9][0-9]*)$/.exec(key);
    if (!match) continue;
    closed.push({ id: match[1] === 'pr' ? `PR#${match[2]}` : `#${match[2]}`, note: 'closed' });
  }

  return {
    closed,
    active,
    needsAttention,
    hopper,
    n: closed.length + openKeys.size,
  };
}

/**
 * Formats the wrap-safe (~50-col) ruled 4-state clean-slate tracker block and itemized bucket lines.
 * Accepts optional timing fields (`estTime`, `avgTicketMinutes`, `elapsedMinutes`), `mainSha`, and
 * in-block artifact metadata (`artifactOpen`, `artifactTitle`); null/non-object snapshots fall back
 * to an empty `0/0` done block and strings with control/bidi chars or `│` fail closed to fallback/omission.
 * Emits a 20-codepoint colored bar (`🟩🟦🟨⬜`) with zero side borders (`│`) and zero `%` in generated
 * tracker lines (percent-encoding is preserved only inside `artifactOpen` URLs).
 */
export function formatDriveProgressBar(snapshot = {}) {
  const safeSnapshot = snapshot && typeof snapshot === 'object' && !Array.isArray(snapshot) ? snapshot : {};
  const closed = driveItems(safeSnapshot.closed);
  const active = driveItems(safeSnapshot.active);
  const needsAttention = driveItems(safeSnapshot.needsAttention);
  const hopper = driveItems(safeSnapshot.hopper);
  const counts = {
    closed: closed.length,
    active: active.length,
    needsAttention: needsAttention.length,
    hopper: hopper.length,
  };
  const total = counts.closed + counts.active + counts.needsAttention + counts.hopper;
  const cells = allocateDriveProgressCells(counts);
  const bar = DRIVE_BAR_BUCKETS.map((bucket) => DRIVE_BAR_GLYPHS[bucket].repeat(cells[bucket])).join('');
  const mainSha = driveText(safeSnapshot.mainSha);
  const closedExtra = mainSha ? ` (main at ${mainSha})` : '';
  const artifactOpen = driveText(safeSnapshot.artifactOpen, true);
  const artifactTitle = driveText(safeSnapshot.artifactTitle) || DEFAULT_DRIVE_ARTIFACT_TITLE;

  return [
    DRIVE_BAR_TOP_RULE,
    `[${bar}] ${counts.closed}/${total}`,
    `${DRIVE_BAR_GLYPHS.closed} ${counts.closed} closed · ${DRIVE_BAR_GLYPHS.active} ${counts.active} active · ${DRIVE_BAR_GLYPHS.needsAttention} ${counts.needsAttention} attn · ${DRIVE_BAR_GLYPHS.hopper} ${counts.hopper} hopper`,
    `Est Time: ${formatDriveEstTime(counts, safeSnapshot)}`,
    ...(artifactOpen ? ['', `📄 ${artifactTitle}`, `   ${artifactOpen}`] : []),
    DRIVE_BAR_BOTTOM_RULE,
    '',
    formatDriveBucketLine('Closed', closed, closedExtra),
    formatDriveBucketLine('Active', active),
    formatDriveBucketLine('Needs Attention', needsAttention),
    formatDriveBucketLine('Hopper', hopper),
  ].join('\n');
}

/** Parses and validates `/owo-drive` command-line flags, returning `{ ok: true, ... }` or `{ ok: false, error }`. */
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
      if (!Number.isSafeInteger(parsed) || parsed < MIN_DRIVE_TIMEOUT_MS || parsed > MAX_TIMEOUT_MS) {
        return {
          ok: false,
          error: `--timeout-ms must be an integer in ${MIN_DRIVE_TIMEOUT_MS}..${MAX_TIMEOUT_MS}`,
        };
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

/** Extracts concatenated plain text from a Pi assistant RPC message object. */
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

/** Formats the structured ticket-runbook Mode-2 PR-ready brief for an isolated Pi ticket worker. */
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
    'On PR-ready or parked exit, leave a conversation-free handoff note: outcome, remaining gate, and the check that proves it.',
    'If you repeatedly rediscover the same constraint or lose the target outcome, stop thrashing and ask the driver to spawn a fresh worker on a narrower sub-question.',
  ]
    .filter((line) => line.length > 0)
    .join('\n');
}

/** Formats the read-only Step-4 diff review prompt for one independent review lane. */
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

/** Builds the driver-safe dispatch tool result omitting raw `rpc.messages` and capping `finalText` (`RULE-052`). */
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

/**
 * Strict `0x0A` (LF) byte-level JSONL frame decoder with per-frame byte cap and recovery.
 * Never uses `node:readline` because readline splits on `U+2028`/`U+2029` inside JSON strings.
 */
export class LfJsonlDecoder {
  constructor(maxLineBytes = MAX_RPC_LINE_BYTES) {
    this.remainder = Buffer.alloc(0);
    this.oversizedDiscard = false;
    this.maxLineBytes = maxLineBytes;
  }

  /** Consumes one raw `Buffer` chunk and returns all complete decoded frames or protocol error entries. */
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

  /** Flushes any trailing unterminated frame at EOF before stream finalization. */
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

  /** Strips a single trailing CR (`0x0D`) and parses a single UTF-8 JSON object frame. */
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
        return {
          ok: false,
          error: 'RPC JSONL line must be a JSON object',
          raw: text.slice(0, MAX_PROTOCOL_RAW_PREVIEW),
        };
      }
      return { ok: true, value: parsed };
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      return {
        ok: false,
        error: `malformed RPC JSONL: ${detail}`,
        raw: text.slice(0, MAX_PROTOCOL_RAW_PREVIEW),
      };
    }
  }
}
