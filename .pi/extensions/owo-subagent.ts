// OwO Harness Pi RPC subagent and Step-4 review runner (zero npm dependencies, Node built-ins only).
// Registers deterministic Pi tools (owo_dispatch_ticket, owo_review_fanout) and /owo-drive command
// driving isolated `pi --mode rpc --no-session` child processes over strict 0x0A LF JSONL.
// Enforces OWO_PI_SUBAGENT=1, non-symlink owo-guard.ts, isolated git worktrees (RULE-034),
// exact file-set collision gating (RULE-053), ticket.sh claim/handoff fencing, and bounded abort teardown.

import { spawn } from 'node:child_process';
import type { ChildProcess } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

export type TicketTier = 'Small' | 'Standard' | 'Operational' | 'Research';
export type ThinkingLevel = 'low' | 'medium' | 'high';
export type ReviewLaneId = 'correctness' | 'spec-standards' | 'smallest-fix' | 'blast-radius';

export type SubagentErrorCode =
  | 'INVALID_INPUT'
  | 'GUARD_UNAVAILABLE'
  | 'RECURSION_BLOCKED'
  | 'FILE_COLLISION'
  | 'CLAIM_CONFLICT'
  | 'CLAIM_FENCED'
  | 'CLAIM_ERROR'
  | 'WORKTREE_ERROR'
  | 'RPC_PROTOCOL_ERROR'
  | 'RPC_COMMAND_FAILED'
  | 'WORKER_ABORTED'
  | 'WORKER_TIMED_OUT'
  | 'WORKER_EXITED_EARLY';

export class SubagentError extends Error {
  code: SubagentErrorCode;
  details?: Record<string, unknown>;

  constructor(code: SubagentErrorCode, message: string, details?: Record<string, unknown>) {
    super(message);
    this.name = 'SubagentError';
    this.code = code;
    this.details = details;
  }
}

export interface ReviewLaneSpec {
  id: ReviewLaneId;
  filename: string;
  title: string;
  focus: string;
}

export interface ActiveSlot {
  issue: number;
  branch?: string;
  worktreePath?: string;
  ownedFiles: string[];
}

export interface TicketCandidate {
  issue: number;
  slug: string;
  tier: TicketTier | string;
  ownedFiles: string[];
  blockers?: number[];
  title?: string;
  body?: string;
  [key: string]: unknown;
}

export interface HeldTicket {
  issue: number;
  reason: 'file_collision' | 'concurrency_limit';
  collidingWithIssues: number[];
  collidingFiles: string[];
}

export interface BlockedTicket {
  issue: number;
  blockers: number[];
}

export interface SelectionResult<T extends TicketCandidate = TicketCandidate> {
  selected: T[];
  held: HeldTicket[];
  blocked: BlockedTicket[];
}

export type JsonlDecodeItem =
  | { ok: true; value: Record<string, unknown> }
  | { ok: false; error: string; raw: string };

export interface PiRpcSessionOptions {
  prompt: string;
  cwd: string;
  thinking: ThinkingLevel;
  model?: string;
  extraEnv?: Record<string, string>;
  depth?: number;
  timeoutMs?: number;
  abortGraceMs?: number;
  termGraceMs?: number;
  settleGraceMs?: number;
  signal?: AbortSignal;
  onEvent?: (event: Record<string, unknown>) => void;
}

export interface PiRpcResult {
  ok: boolean;
  status: 'completed' | 'aborted' | 'timed_out' | 'failed';
  finalText: string;
  messages: unknown[];
  eventsCount: number;
  protocolErrors: string[];
  stderr: string;
  exitCode: number | null;
  signal: NodeJS.Signals | null;
  escalatedSignal: NodeJS.Signals | null;
  abortSent: boolean;
  durationMs: number;
  error?: string;
}

export interface ClaimOutcome {
  ok: boolean;
  code?: 'CLAIM_CONFLICT' | 'CLAIM_FENCED' | 'CLAIM_ERROR';
  exitCode: number | null;
  epoch?: number;
  expiresAt?: string;
  stdout: string;
  stderr: string;
}

export interface DispatchTicketOptions {
  issue: number;
  slug: string;
  tier: TicketTier | string;
  ownedFiles: string[];
  prompt?: string;
  repo?: string;
  repoPath: string;
  worktreesRoot?: string;
  scratchpadRoot?: string;
  driverActor?: string;
  workerActor?: string;
  branchHandle?: string;
  baseRef?: string;
  model?: string;
  ttlMinutes?: number;
  timeoutMs?: number;
  abortGraceMs?: number;
  termGraceMs?: number;
  settleGraceMs?: number;
  skipFetch?: boolean;
  handoffToDriver?: boolean;
  handoffReason?: string;
  activeTickets?: ActiveSlot[];
  signal?: AbortSignal;
  extraEnv?: Record<string, string>;
  onEvent?: (event: Record<string, unknown>) => void;
}

export interface DispatchTicketResult {
  ok: boolean;
  status: 'pr_ready' | 'failed' | 'aborted' | 'timed_out' | 'fenced' | 'collision' | 'claim_conflict';
  code?: SubagentErrorCode;
  issue: number;
  branch?: string;
  worktreePath?: string;
  scratchDir?: string;
  thinking?: ThinkingLevel;
  workerActor?: string;
  driverActor?: string;
  claim?: ClaimOutcome;
  handoff?: ClaimOutcome;
  rpc?: PiRpcResult;
  collidingWithIssues?: number[];
  collidingFiles?: string[];
  error?: string;
}

export interface ReviewFanoutOptions {
  issue: number;
  slug: string;
  tier?: TicketTier | string;
  workdir: string;
  scratchpadRoot: string;
  baseRef?: string;
  planSummary?: string;
  lanes?: ReviewLaneId[];
  model?: string;
  timeoutMs?: number;
  abortGraceMs?: number;
  termGraceMs?: number;
  settleGraceMs?: number;
  signal?: AbortSignal;
  extraEnv?: Record<string, string>;
}

export interface ReviewLaneResult {
  lane: ReviewLaneId;
  title: string;
  outputPath: string;
  ok: boolean;
  status: PiRpcResult['status'];
  durationMs: number;
  ratchetLines: string[];
  error?: string;
}

export interface ReviewFanoutResult {
  ok: boolean;
  issue: number;
  thinking: ThinkingLevel;
  reviewsDir: string;
  lanes: ReviewLaneResult[];
  ratchetLines: string[];
}

export interface DriveLoopOptions<T extends TicketCandidate = TicketCandidate> {
  survey: () => Promise<T[]>;
  dispatch: (ticket: T, activeSlots: ReadonlyArray<ActiveSlot>) => Promise<Record<string, unknown> & { ok: boolean; status?: string }>;
  onHandoff?: (ticket: T, result: Record<string, unknown>) => Promise<void>;
  maxConcurrency?: number;
  signal?: AbortSignal;
  onProgress?: (event: { kind: string; issue?: number; detail: string }) => void;
}

export interface DriveLoopResult {
  completed: Array<{ issue: number; result: Record<string, unknown> }>;
  failed: Array<{ issue: number; result: Record<string, unknown> }>;
  blocked: BlockedTicket[];
  held: HeldTicket[];
  aborted: boolean;
}

export interface SubagentRuntimeOptions {
  piBin?: string;
  ticketScriptPath?: string;
  guardExtensionPath?: string;
  currentDepth?: number;
  env?: NodeJS.ProcessEnv;
}

export interface SubagentRuntime {
  piBin: string;
  ticketScriptPath: string;
  guardExtensionPath: string;
  currentDepth: number;
  env: NodeJS.ProcessEnv;
  activeSlots: Map<number, ActiveSlot>;
  processes: ActiveProcessRegistry;
}

interface PiUi {
  notify?: (message: string, level?: string) => void;
}

interface PiContext {
  cwd?: unknown;
  ui?: PiUi;
}

interface PiToolUpdatePayload {
  content: Array<{ type: 'text'; text: string }>;
  details?: Record<string, unknown>;
}

interface PiToolResult {
  content: Array<{ type: 'text'; text: string }>;
  details?: Record<string, unknown>;
  isError?: boolean;
}

interface PiToolDefinition {
  name: string;
  label: string;
  description: string;
  parameters: Record<string, unknown>;
  execute: (
    toolCallId: string,
    params: Record<string, unknown>,
    signal?: AbortSignal,
    onUpdate?: (update: PiToolUpdatePayload) => void,
    ctx?: PiContext,
  ) => Promise<PiToolResult>;
}

interface PiCommandOptions {
  description: string;
  handler: (args: string | undefined, ctx?: PiContext) => Promise<void> | void;
}

interface PiExtensionAPI {
  registerTool?(definition: PiToolDefinition): void;
  registerCommand?(name: string, options: PiCommandOptions): void;
  on?(
    eventName: 'session_shutdown',
    handler: (event: unknown, ctx?: PiContext) => Promise<void> | void,
  ): void;
}

const currentDir = path.dirname(fileURLToPath(import.meta.url));
const pluginRoot = path.resolve(currentDir, '../..');
const defaultGuardExtensionPath = path.join(pluginRoot, '.pi', 'extensions', 'owo-guard.ts');
const defaultTicketScriptPath = path.join(pluginRoot, 'tools', 'ticket', 'ticket.sh');

// Maximum single JSONL frame size (4 MiB) to guard against unbounded memory growth on runaway stdout.
const MAX_RPC_LINE_BYTES = 4 * 1024 * 1024;
// Default wall-clock budget for a ticket worker RPC session (30 minutes).
const DEFAULT_WORKER_TIMEOUT_MS = 30 * 60 * 1000;
// Default wall-clock budget for a single Step-4 review lane (10 minutes).
const DEFAULT_REVIEW_TIMEOUT_MS = 10 * 60 * 1000;
// Grace period after sending RPC {"type":"abort"} before escalating to SIGTERM.
const DEFAULT_ABORT_GRACE_MS = 5_000;
// Grace period after SIGTERM before escalating to SIGKILL on the child process group.
const DEFAULT_TERM_GRACE_MS = 2_000;
// Brief settle delay after agent_end in case Pi immediately begins auto-retry or compaction.
const DEFAULT_SETTLE_GRACE_MS = 50;
// Timeout for short helper commands (git worktree, ticket.sh, gh).
const DEFAULT_CMD_TIMEOUT_MS = 30_000;
// Bounded stdout/stderr capture per helper process (256 KiB).
const MAX_HELPER_OUTPUT_BYTES = 256 * 1024;
// Default concurrent ticket workers for /owo-drive.
const DEFAULT_MAX_CONCURRENCY = 4;
// Hard upper cap on parallel ticket workers to prevent runaway fan-out.
const MAX_CONCURRENCY_LIMIT = 16;
// Maximum nesting depth: driver (0) -> ticket worker (1) -> Step-4 review worker (2).
const MAX_SUBAGENT_DEPTH = 2;

const CONTROL_OR_BIDI_RE = /[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]/;
const REPO_SLUG_RE = /^[A-Za-z0-9_][A-Za-z0-9._-]*\/[A-Za-z0-9_][A-Za-z0-9._-]*$/;
const HANDLE_RE = /^[a-z0-9][a-z0-9._-]{0,63}$/;
const ACTOR_RE = /^[a-z0-9][a-z0-9._@/-]{0,127}$/;
const REF_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$/;
const RATCHET_LINE_RE = /^\s*(?:[-*]\s*)?(ratchet-candidate:[^\n]+|ratchet:\s*none[^\n]*)$/gim;

const TIER_THINKING_MAP: Record<string, ThinkingLevel> = Object.freeze(
  Object.assign(Object.create(null) as Record<string, ThinkingLevel>, {
    small: 'low',
    standard: 'medium',
    operational: 'medium',
    research: 'high',
  }),
);

export const REVIEW_LANES: ReadonlyArray<ReviewLaneSpec> = Object.freeze([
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

const REVIEW_LANE_BY_ID: Record<string, ReviewLaneSpec> = Object.freeze(
  Object.assign(
    Object.create(null) as Record<string, ReviewLaneSpec>,
    Object.fromEntries(REVIEW_LANES.map((lane) => [lane.id, lane])),
  ),
);

function logErr(context: string, error: unknown): void {
  const detail = error instanceof Error ? error.message : String(error);
  process.stderr.write(`owo-subagent: ${context}: ${detail}\n`);
}

function safeHomedir(env: NodeJS.ProcessEnv = process.env): string {
  if (env.HOME && env.HOME.length > 0) return env.HOME;
  try {
    return os.homedir();
  } catch (error) {
    logErr('failed to resolve home directory', error);
    return '';
  }
}

function resolveOwoHome(env: NodeJS.ProcessEnv = process.env): string | null {
  if (env.OWO_HOME && env.OWO_HOME.length > 0) return env.OWO_HOME;
  const home = safeHomedir(env);
  if (!home) return null;
  const dotOwo = path.join(home, '.owo');
  try {
    fs.lstatSync(dotOwo);
    return dotOwo;
  } catch (error) {
    if (!error || typeof error !== 'object' || !('code' in error) || error.code !== 'ENOENT') {
      logErr(`failed to stat ${dotOwo}`, error);
    }
  }
  const legacyContext = path.join(home, 'context');
  try {
    fs.lstatSync(legacyContext);
    return legacyContext;
  } catch (error) {
    if (!error || typeof error !== 'object' || !('code' in error) || error.code !== 'ENOENT') {
      logErr(`failed to stat ${legacyContext}`, error);
    }
  }
  return dotOwo;
}

function resolveBranchHandle(explicit: string | undefined, env: NodeJS.ProcessEnv): string {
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

  const owoHome = resolveOwoHome(env);
  if (owoHome) {
    const machineEnvPath = path.join(owoHome, 'machine.env');
    try {
      const content = fs.readFileSync(machineEnvPath, 'utf8');
      for (const rawLine of content.split('\n')) {
        const line = rawLine.trim();
        if (!line || line.startsWith('#')) continue;
        const match = /^BRANCH_HANDLE=(.+)$/.exec(line);
        if (match) {
          const val = match[1].trim().replace(/^['"]|['"]$/g, '').toLowerCase();
          if (HANDLE_RE.test(val) && !val.includes('..')) {
            return val;
          }
        }
      }
    } catch (error) {
      if (!error || typeof error !== 'object' || !('code' in error) || error.code !== 'ENOENT') {
        logErr(`failed to read ${machineEnvPath}`, error);
      }
    }
  }

  const user = (env.USER || env.LOGNAME || 'agent')
    .toLowerCase()
    .replace(/[^a-z0-9._-]/g, '');
  return HANDLE_RE.test(user) ? user : 'agent';
}

function defaultHostSlug(): string {
  try {
    const host = os.hostname().toLowerCase().replace(/[^a-z0-9.-]/g, '');
    return host || 'localhost';
  } catch (error) {
    logErr('failed to resolve hostname', error);
    return 'localhost';
  }
}

function validateActorId(actor: string, label: string): string {
  const clean = actor.trim().toLowerCase();
  if (!ACTOR_RE.test(clean) || clean.includes('..')) {
    throw new SubagentError('INVALID_INPUT', `invalid ${label} actor id '${actor}'`);
  }
  return clean;
}

function validateRepoSlug(repo: string | undefined): string | undefined {
  if (repo === undefined) return undefined;
  const trimmed = repo.trim();
  if (!trimmed) return undefined;
  if (!REPO_SLUG_RE.test(trimmed) || trimmed.includes('..')) {
    throw new SubagentError('INVALID_INPUT', `invalid repo slug '${repo}' (expected owner/repo)`);
  }
  return trimmed;
}

function validateRefName(ref: string | undefined, label: string): string | undefined {
  if (ref === undefined) return undefined;
  const trimmed = ref.trim();
  if (!trimmed) return undefined;
  if (!REF_NAME_RE.test(trimmed) || trimmed.includes('..') || trimmed.startsWith('-')) {
    throw new SubagentError('INVALID_INPUT', `invalid ${label} '${ref}'`);
  }
  return trimmed;
}

export function validateIssueNumber(issue: unknown): number {
  if (typeof issue !== 'number' || !Number.isSafeInteger(issue) || issue <= 0) {
    throw new SubagentError('INVALID_INPUT', `issue must be a positive integer, got ${String(issue)}`);
  }
  return issue;
}

export function sanitizeSlug(raw: unknown): string {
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

export function mapTierToThinking(tier: unknown): ThinkingLevel {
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

export function normalizeOwnedFile(rawPath: unknown, repoRoot?: string): string {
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

function normalizeOwnedFileList(files: readonly string[], repoRoot?: string): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (const file of files) {
    const norm = normalizeOwnedFile(file, repoRoot);
    if (!seen.has(norm)) {
      seen.add(norm);
      out.push(norm);
    }
  }
  return out;
}

export function hasFileCollision(
  filesA: readonly string[],
  filesB: readonly string[],
  repoRoot?: string,
): string[] {
  const normA = normalizeOwnedFileList(filesA, repoRoot);
  const normB = normalizeOwnedFileList(filesB, repoRoot);
  if (normA.length === 0 || normB.length === 0) {
    return [];
  }

  const collisions = new Set<string>();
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

function effectiveOwnedFiles(ownedFiles: readonly string[], repoRoot?: string): string[] {
  const normalized = normalizeOwnedFileList(ownedFiles, repoRoot);
  // Undeclared empty ownedFiles behaves as exclusive wildcard so it never races parallel worktrees.
  return normalized.length === 0 ? ['*'] : normalized;
}

export function selectDispatchableTickets<T extends TicketCandidate>(
  candidates: readonly T[],
  activeSlots: ReadonlyArray<ActiveSlot>,
  maxConcurrency = DEFAULT_MAX_CONCURRENCY,
  repoRoot?: string,
): SelectionResult<T> {
  if (!Number.isSafeInteger(maxConcurrency) || maxConcurrency <= 0 || maxConcurrency > MAX_CONCURRENCY_LIMIT) {
    throw new SubagentError(
      'INVALID_INPUT',
      `maxConcurrency must be an integer in 1..${MAX_CONCURRENCY_LIMIT}, got ${String(maxConcurrency)}`,
    );
  }

  const activeIssueIds = new Set(activeSlots.map((slot) => slot.issue));
  const reservedSlots: Array<{ issue: number; files: string[] }> = activeSlots.map((slot) => ({
    issue: slot.issue,
    files: effectiveOwnedFiles(slot.ownedFiles, repoRoot),
  }));

  const sorted = [...candidates].sort((a, b) => a.issue - b.issue);
  const selected: T[] = [];
  const held: HeldTicket[] = [];
  const blocked: BlockedTicket[] = [];

  for (const candidate of sorted) {
    if (activeIssueIds.has(candidate.issue)) {
      continue;
    }
    if (candidate.blockers && candidate.blockers.length > 0) {
      blocked.push({ issue: candidate.issue, blockers: [...candidate.blockers] });
      continue;
    }

    const candidateFiles = effectiveOwnedFiles(candidate.ownedFiles, repoRoot);
    const collidingIssues: number[] = [];
    const collidingFilesSet = new Set<string>();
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

export function parseOwnedFilesFromIssueBody(body: string): string[] {
  const lines = body.replace(/\r\n/g, '\n').split('\n');
  let inOwnedSection = false;
  const files: string[] = [];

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
      logErr(`ignoring unparseable owned-file line '${item}'`, error);
    }
  }
  return normalizeOwnedFileList(files);
}

export function extractRatchetCandidates(markdown: string): string[] {
  const found: string[] = [];
  let match: RegExpExecArray | null;
  RATCHET_LINE_RE.lastIndex = 0;
  while ((match = RATCHET_LINE_RE.exec(markdown)) !== null) {
    const line = match[1].trim();
    if (line && !found.includes(line)) {
      found.push(line);
    }
  }
  return found;
}

export function parseDriveCommandArgs(rawArgs: string | undefined): {
  ok: true;
  repo?: string;
  maxConcurrency: number;
  dryRun: boolean;
  includeOthers: boolean;
  timeoutMs: number;
} | {
  ok: false;
  error: string;
} {
  const tokens =
    typeof rawArgs === 'string'
      ? rawArgs
          .trim()
          .split(/\s+/)
          .filter((tok) => tok.length > 0)
      : [];

  let repo: string | undefined;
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
      if (!Number.isSafeInteger(parsed) || parsed < 100) {
        return { ok: false, error: '--timeout-ms must be an integer >= 100' };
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

// Strict 0x0A (LF) byte-level JSONL frame decoder.
// Never uses node:readline because readline splits on U+2028/U+2029 inside JSON strings.
export class LfJsonlDecoder {
  private remainder: Buffer = Buffer.alloc(0);
  private oversizedDiscard = false;
  private maxLineBytes: number;

  constructor(maxLineBytes = MAX_RPC_LINE_BYTES) {
    this.maxLineBytes = maxLineBytes;
  }

  push(chunk: Buffer): JsonlDecodeItem[] {
    if (chunk.length === 0) return [];
    const results: JsonlDecodeItem[] = [];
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

  flush(): JsonlDecodeItem[] {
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

  private decodeFrame(rawFrame: Buffer): JsonlDecodeItem | null {
    const trimmedFrame =
      rawFrame.length > 0 && rawFrame[rawFrame.length - 1] === 0x0d
        ? rawFrame.subarray(0, rawFrame.length - 1)
        : rawFrame;
    if (trimmedFrame.length === 0) return null;

    const text = trimmedFrame.toString('utf8');
    if (text.trim().length === 0) return null;

    try {
      const parsed: unknown = JSON.parse(text);
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
        return { ok: false, error: 'RPC JSONL line must be a JSON object', raw: text.slice(0, 256) };
      }
      return { ok: true, value: parsed as Record<string, unknown> };
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      return { ok: false, error: `malformed RPC JSONL: ${detail}`, raw: text.slice(0, 256) };
    }
  }
}

function writeRpcLine(child: ChildProcess, payload: Record<string, unknown>): boolean {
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

function terminateProcessGroup(child: ChildProcess, signal: NodeJS.Signals): void {
  // Guard pid > 0: signaling pid 0 would signal the current process group.
  if (
    typeof child.pid !== 'number' ||
    child.pid <= 0 ||
    child.exitCode !== null ||
    child.signalCode !== null
  ) {
    return;
  }
  try {
    process.kill(-child.pid, signal);
    return;
  } catch (error) {
    if (error && typeof error === 'object' && 'code' in error && error.code === 'ESRCH') {
      return;
    }
  }
  try {
    child.kill(signal);
  } catch (error) {
    if (!error || typeof error !== 'object' || !('code' in error) || error.code !== 'ESRCH') {
      logErr(`failed to send ${signal} to child ${child.pid}`, error);
    }
  }
}

export class ActiveProcessRegistry {
  private entries = new Set<{ abort: () => Promise<void> }>();

  register(entry: { abort: () => Promise<void> }): () => void {
    this.entries.add(entry);
    return () => {
      this.entries.delete(entry);
    };
  }

  size(): number {
    return this.entries.size;
  }

  async shutdownAll(): Promise<void> {
    const active = [...this.entries];
    await Promise.allSettled(active.map((entry) => entry.abort()));
  }
}

export function verifyGuardExtension(guardPath: string): string {
  const resolved = path.resolve(guardPath);
  let stats: fs.Stats;
  try {
    stats = fs.lstatSync(resolved);
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    throw new SubagentError(
      'GUARD_UNAVAILABLE',
      `required owo-guard.ts extension unavailable at ${resolved}: ${detail}`,
    );
  }
  if (stats.isSymbolicLink()) {
    throw new SubagentError(
      'GUARD_UNAVAILABLE',
      `refusing symlinked owo-guard.ts extension at ${resolved} (fail-closed)`,
    );
  }
  if (!stats.isFile()) {
    throw new SubagentError(
      'GUARD_UNAVAILABLE',
      `owo-guard.ts path is not a regular file: ${resolved} (fail-closed)`,
    );
  }
  return resolved;
}

function resolveCurrentDepth(env: NodeJS.ProcessEnv): number {
  const raw = env.OWO_PI_SUBAGENT_DEPTH;
  if (raw !== undefined && /^\d+$/.test(raw.trim())) {
    return Number(raw.trim());
  }
  return env.OWO_PI_SUBAGENT === '1' ? 1 : 0;
}

export function createSubagentRuntime(options: SubagentRuntimeOptions = {}): SubagentRuntime {
  const env = options.env ?? process.env;
  return {
    piBin: options.piBin ?? env.OWO_PI_BIN ?? 'pi',
    ticketScriptPath: options.ticketScriptPath ?? defaultTicketScriptPath,
    guardExtensionPath: options.guardExtensionPath ?? defaultGuardExtensionPath,
    currentDepth: options.currentDepth ?? resolveCurrentDepth(env),
    env,
    activeSlots: new Map<number, ActiveSlot>(),
    processes: new ActiveProcessRegistry(),
  };
}

function extractMessageText(message: unknown): string {
  if (!message || typeof message !== 'object' || Array.isArray(message)) return '';
  const record = message as Record<string, unknown>;
  const content = record.content;
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) return '';
  const parts: string[] = [];
  for (const block of content) {
    if (typeof block === 'string') {
      parts.push(block);
    } else if (block && typeof block === 'object' && !Array.isArray(block)) {
      const rec = block as Record<string, unknown>;
      if (rec.type === 'text' && typeof rec.text === 'string') {
        parts.push(rec.text);
      }
    }
  }
  return parts.join('');
}

export async function runPiRpcSession(
  options: PiRpcSessionOptions,
  runtime: SubagentRuntime = createSubagentRuntime(),
): Promise<PiRpcResult> {
  const startedAt = Date.now();
  const nextDepth = options.depth ?? runtime.currentDepth + 1;
  if (nextDepth > MAX_SUBAGENT_DEPTH) {
    throw new SubagentError(
      'RECURSION_BLOCKED',
      `refusing nested Pi subagent at depth ${nextDepth} (max ${MAX_SUBAGENT_DEPTH})`,
    );
  }

  const verifiedGuard = verifyGuardExtension(runtime.guardExtensionPath);
  const timeoutMs = options.timeoutMs ?? DEFAULT_WORKER_TIMEOUT_MS;
  const abortGraceMs = options.abortGraceMs ?? DEFAULT_ABORT_GRACE_MS;
  const termGraceMs = options.termGraceMs ?? DEFAULT_TERM_GRACE_MS;
  const settleGraceMs = options.settleGraceMs ?? DEFAULT_SETTLE_GRACE_MS;

  const args = [
    '--mode',
    'rpc',
    '--no-session',
    '--thinking',
    options.thinking,
    '--extension',
    verifiedGuard,
  ];
  if (options.model) {
    if (CONTROL_OR_BIDI_RE.test(options.model) || options.model.startsWith('-')) {
      throw new SubagentError('INVALID_INPUT', `invalid model '${options.model}'`);
    }
    args.push('--model', options.model);
  }

  // OWO_PI_SUBAGENT=1 and OWO_PI_SUBAGENT_DEPTH are enforced last so caller extraEnv cannot strip them.
  const childEnv: NodeJS.ProcessEnv = {
    ...runtime.env,
    ...(options.extraEnv ?? {}),
    OWO_PI_SUBAGENT: '1',
    OWO_PI_SUBAGENT_DEPTH: String(nextDepth),
  };

  if (options.signal?.aborted) {
    return {
      ok: false,
      status: 'aborted',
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

  return new Promise<PiRpcResult>((resolve) => {
    let settled = false;
    let completionMarked = false;
    let abortReason: 'aborted' | 'timed_out' | null = null;
    let abortSent = false;
    let escalatedSignal: NodeJS.Signals | null = null;
    let rpcError: string | undefined;
    let eventsCount = 0;
    let finalText = '';
    const messages: unknown[] = [];
    const protocolErrors: string[] = [];
    const stderrChunks: Buffer[] = [];
    let stderrBytes = 0;

    let wallTimer: ReturnType<typeof setTimeout> | null = null;
    let settleTimer: ReturnType<typeof setTimeout> | null = null;
    let abortGraceTimer: ReturnType<typeof setTimeout> | null = null;
    let termGraceTimer: ReturnType<typeof setTimeout> | null = null;

    const decoder = new LfJsonlDecoder(MAX_RPC_LINE_BYTES);
    const promptReqId = `prompt-${crypto.randomBytes(4).toString('hex')}`;

    const clearAllTimers = (): void => {
      if (wallTimer) clearTimeout(wallTimer);
      if (settleTimer) clearTimeout(settleTimer);
      if (abortGraceTimer) clearTimeout(abortGraceTimer);
      if (termGraceTimer) clearTimeout(termGraceTimer);
      wallTimer = null;
      settleTimer = null;
      abortGraceTimer = null;
      termGraceTimer = null;
    };

    let child: ChildProcess;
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

    const initiateAbort = (reason: 'aborted' | 'timed_out'): void => {
      if (settled || abortReason !== null) return;
      abortReason = reason;
      if (settleTimer) {
        clearTimeout(settleTimer);
        settleTimer = null;
      }

      const abortReqId = `abort-${crypto.randomBytes(4).toString('hex')}`;
      abortSent = writeRpcLine(child, { id: abortReqId, type: 'abort' });

      abortGraceTimer = setTimeout(() => {
        if (settled) return;
        escalatedSignal = 'SIGTERM';
        terminateProcessGroup(child, 'SIGTERM');

        termGraceTimer = setTimeout(() => {
          if (settled) return;
          escalatedSignal = 'SIGKILL';
          terminateProcessGroup(child, 'SIGKILL');
          child.stdin?.destroy();
          child.stdout?.destroy();
          child.stderr?.destroy();
        }, termGraceMs);
      }, abortGraceMs);
    };

    const markCompleteAndClose = (): void => {
      if (settled || completionMarked || abortReason !== null) return;
      completionMarked = true;
      if (settleTimer) {
        clearTimeout(settleTimer);
        settleTimer = null;
      }
      try {
        child.stdin?.end();
      } catch (error) {
        logErr('failed to close RPC stdin on completion', error);
      }
      // Guard against a child that ignores EOF on stdin after settling.
      abortGraceTimer = setTimeout(() => {
        if (settled) return;
        escalatedSignal = 'SIGTERM';
        terminateProcessGroup(child, 'SIGTERM');
        termGraceTimer = setTimeout(() => {
          if (settled) return;
          escalatedSignal = 'SIGKILL';
          terminateProcessGroup(child, 'SIGKILL');
          child.stdout?.destroy();
          child.stderr?.destroy();
        }, termGraceMs);
      }, abortGraceMs);
    };

    const onExternalAbort = (): void => {
      initiateAbort('aborted');
    };
    options.signal?.addEventListener('abort', onExternalAbort, { once: true });

    let exitResolve: (() => void) | null = null;
    const exitedPromise = new Promise<void>((res) => {
      exitResolve = res;
    });
    const unregisterProcess = runtime.processes.register({
      abort: async () => {
        initiateAbort('aborted');
        await exitedPromise;
      },
    });

    const finalize = (code: number | null, signal: NodeJS.Signals | null, spawnErr?: string): void => {
      if (settled) return;
      settled = true;
      clearAllTimers();
      options.signal?.removeEventListener('abort', onExternalAbort);
      unregisterProcess();
      exitResolve?.();

      for (const item of decoder.flush()) {
        handleDecodedItem(item);
      }

      const stderrText = Buffer.concat(stderrChunks).toString('utf8').trim();
      const durationMs = Date.now() - startedAt;

      if (spawnErr) {
        resolve({
          ok: false,
          status: 'failed',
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
          error: spawnErr,
        });
        return;
      }

      if (abortReason === 'timed_out') {
        resolve({
          ok: false,
          status: 'timed_out',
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
          error: `Pi RPC worker timed out after ${timeoutMs}ms`,
        });
        return;
      }

      if (abortReason === 'aborted') {
        resolve({
          ok: false,
          status: 'aborted',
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
          error: 'Pi RPC worker aborted',
        });
        return;
      }

      if (rpcError) {
        resolve({
          ok: false,
          status: 'failed',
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
          error: rpcError,
        });
        return;
      }

      if (protocolErrors.length > 0) {
        resolve({
          ok: false,
          status: 'failed',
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
          error: protocolErrors[0],
        });
        return;
      }

      const ok = completionMarked && code === 0;
      resolve({
        ok,
        status: ok ? 'completed' : 'failed',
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
        error: ok
          ? undefined
          : !completionMarked
            ? `Pi RPC worker exited before agent_settled/agent_end (code=${code ?? 'null'}, signal=${signal ?? 'none'})`
            : `Pi RPC worker exited with code ${code ?? 'null'}`,
      });
    };

    const handleDecodedItem = (item: JsonlDecodeItem): void => {
      if (!item.ok) {
        protocolErrors.push(item.error);
        return;
      }
      const ev = item.value;
      eventsCount += 1;
      options.onEvent?.(ev);

      const evType = typeof ev.type === 'string' ? ev.type : '';

      if (evType === 'response' && ev.id === promptReqId && ev.success === false) {
        rpcError = typeof ev.error === 'string' ? ev.error : 'prompt RPC command failed';
        initiateAbort('aborted');
        return;
      }

      if (evType === 'extension_ui_request' && typeof ev.id === 'string') {
        // Headless RPC worker has no human TUI; cancel UI requests immediately to prevent deadlock.
        writeRpcLine(child, { type: 'extension_ui_response', id: ev.id, cancelled: true });
        return;
      }

      if (evType === 'message_end' && ev.message && typeof ev.message === 'object') {
        const msg = ev.message as Record<string, unknown>;
        messages.push(msg);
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
          try {
            child.stdin?.end();
          } catch (error) {
            logErr('failed to close stdin after abort settle', error);
          }
          return;
        }
        markCompleteAndClose();
        return;
      }

      if (evType === 'agent_end') {
        if (Array.isArray(ev.messages)) {
          for (const msg of ev.messages) {
            if (msg && typeof msg === 'object' && (msg as Record<string, unknown>).role === 'assistant') {
              const text = extractMessageText(msg);
              if (text) finalText = text;
            }
          }
        }
        if (abortReason !== null) {
          try {
            child.stdin?.end();
          } catch (error) {
            logErr('failed to close stdin after abort agent_end', error);
          }
          return;
        }
        const willContinue =
          ev.willContinue === true ||
          ev.autoRetry === true ||
          ev.compacting === true ||
          ev.settled === false;
        if (!willContinue && !settleTimer) {
          settleTimer = setTimeout(() => {
            settleTimer = null;
            markCompleteAndClose();
          }, settleGraceMs);
        }
      }
    };

    wallTimer = setTimeout(() => {
      initiateAbort('timed_out');
    }, timeoutMs);

    child.stdout?.on('data', (chunk: Buffer) => {
      for (const item of decoder.push(chunk)) {
        handleDecodedItem(item);
      }
    });

    child.stderr?.on('data', (chunk: Buffer) => {
      if (stderrBytes >= MAX_HELPER_OUTPUT_BYTES) return;
      const remaining = MAX_HELPER_OUTPUT_BYTES - stderrBytes;
      const slice = chunk.length > remaining ? chunk.subarray(0, remaining) : chunk;
      stderrChunks.push(slice);
      stderrBytes += slice.length;
    });

    child.stdin?.on('error', (error: NodeJS.ErrnoException) => {
      if (error && error.code === 'EPIPE') return;
      rpcError = `Pi RPC stdin error: ${error.message}`;
    });

    child.on('error', (error: Error) => {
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

function runHelperCommand(
  cmd: string,
  args: string[],
  options: { cwd?: string; env?: NodeJS.ProcessEnv; timeoutMs?: number } = {},
): Promise<{ code: number | null; signal: NodeJS.Signals | null; stdout: string; stderr: string; error?: string }> {
  const timeoutMs = options.timeoutMs ?? DEFAULT_CMD_TIMEOUT_MS;
  return new Promise((resolve) => {
    let settled = false;
    const outChunks: Buffer[] = [];
    const errChunks: Buffer[] = [];
    let outBytes = 0;
    let errBytes = 0;

    let child: ChildProcess;
    try {
      child = spawn(cmd, args, {
        cwd: options.cwd,
        env: options.env ?? process.env,
        stdio: ['ignore', 'pipe', 'pipe'],
        detached: true,
      });
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      resolve({ code: null, signal: null, stdout: '', stderr: '', error: `failed to spawn ${cmd}: ${detail}` });
      return;
    }

    const finish = (
      code: number | null,
      signal: NodeJS.Signals | null,
      error?: string,
    ): void => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({
        code,
        signal,
        stdout: Buffer.concat(outChunks).toString('utf8').trim(),
        stderr: Buffer.concat(errChunks).toString('utf8').trim(),
        error,
      });
    };

    const timer = setTimeout(() => {
      terminateProcessGroup(child, 'SIGKILL');
      child.stdout?.destroy();
      child.stderr?.destroy();
      finish(null, 'SIGKILL', `${cmd} timed out after ${timeoutMs}ms`);
    }, timeoutMs);

    child.stdout?.on('data', (chunk: Buffer) => {
      if (outBytes >= MAX_HELPER_OUTPUT_BYTES) return;
      const slice = chunk.length > MAX_HELPER_OUTPUT_BYTES - outBytes
        ? chunk.subarray(0, MAX_HELPER_OUTPUT_BYTES - outBytes)
        : chunk;
      outChunks.push(slice);
      outBytes += slice.length;
    });

    child.stderr?.on('data', (chunk: Buffer) => {
      if (errBytes >= MAX_HELPER_OUTPUT_BYTES) return;
      const slice = chunk.length > MAX_HELPER_OUTPUT_BYTES - errBytes
        ? chunk.subarray(0, MAX_HELPER_OUTPUT_BYTES - errBytes)
        : chunk;
      errChunks.push(slice);
      errBytes += slice.length;
    });

    child.on('error', (error: Error) => {
      finish(null, null, `failed to spawn ${cmd}: ${error.message}`);
    });

    child.on('close', (code, signal) => {
      finish(code, signal);
    });
  });
}

function parseEpochFromTicketOutput(stdout: string): number | undefined {
  const match = /\bepoch=(\d+)\b/.exec(stdout);
  if (!match) return undefined;
  const parsed = Number(match[1]);
  return Number.isSafeInteger(parsed) ? parsed : undefined;
}

function parseExpiresFromTicketOutput(stdout: string): string | undefined {
  const match = /\bexpires=([^\s]+)\b/.exec(stdout);
  return match ? match[1] : undefined;
}

function mapTicketExitCode(code: number | null): 'CLAIM_CONFLICT' | 'CLAIM_FENCED' | 'CLAIM_ERROR' {
  if (code === 3) return 'CLAIM_CONFLICT';
  if (code === 5) return 'CLAIM_FENCED';
  return 'CLAIM_ERROR';
}

async function runTicketCli(
  runtime: SubagentRuntime,
  args: string[],
  cwd: string,
): Promise<ClaimOutcome> {
  // Run executable directly so both bash scripts and Node test stubs execute cleanly.
  const isExec = (() => {
    try {
      fs.accessSync(runtime.ticketScriptPath, fs.constants.X_OK);
      return true;
    } catch (error) {
      if (!error || typeof error !== 'object' || !('code' in error) || error.code !== 'ENOENT') {
        logErr(`failed to check executable ${runtime.ticketScriptPath}`, error);
      }
      return false;
    }
  })();

  const res = isExec
    ? await runHelperCommand(runtime.ticketScriptPath, args, { cwd, env: runtime.env })
    : await runHelperCommand('bash', [runtime.ticketScriptPath, ...args], { cwd, env: runtime.env });

  if (res.error) {
    return {
      ok: false,
      code: 'CLAIM_ERROR',
      exitCode: res.code,
      stdout: res.stdout,
      stderr: res.error,
    };
  }
  if (res.code === 0) {
    return {
      ok: true,
      exitCode: 0,
      epoch: parseEpochFromTicketOutput(res.stdout),
      expiresAt: parseExpiresFromTicketOutput(res.stdout),
      stdout: res.stdout,
      stderr: res.stderr,
    };
  }
  return {
    ok: false,
    code: mapTicketExitCode(res.code),
    exitCode: res.code,
    stdout: res.stdout,
    stderr: res.stderr,
  };
}

async function gitRefExists(repoPath: string, ref: string, env: NodeJS.ProcessEnv): Promise<boolean> {
  const res = await runHelperCommand('git', ['-C', repoPath, 'rev-parse', '--verify', '--quiet', ref], { env });
  return res.code === 0;
}

async function resolveWorktreeBaseRef(
  repoPath: string,
  explicitBaseRef: string | undefined,
  skipFetch: boolean,
  env: NodeJS.ProcessEnv,
): Promise<string> {
  const remoteCheck = await runHelperCommand('git', ['-C', repoPath, 'remote'], { env });
  const hasOrigin =
    remoteCheck.code === 0 &&
    remoteCheck.stdout
      .split('\n')
      .map((l) => l.trim())
      .includes('origin');

  if (hasOrigin && !skipFetch) {
    const fetchRes = await runHelperCommand('git', ['-C', repoPath, 'fetch', 'origin'], { env });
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

export async function createTicketWorktree(
  options: {
    repoPath: string;
    worktreePath: string;
    branch: string;
    baseRef?: string;
    skipFetch?: boolean;
  },
  env: NodeJS.ProcessEnv = process.env,
): Promise<{ worktreePath: string; branch: string; baseRef: string }> {
  const resolvedRepo = path.resolve(options.repoPath);
  const resolvedWorktree = path.resolve(options.worktreePath);

  if (resolvedWorktree === resolvedRepo || resolvedWorktree.startsWith(`${resolvedRepo}${path.sep}`)) {
    throw new SubagentError(
      'WORKTREE_ERROR',
      `worktreePath '${resolvedWorktree}' must sit outside tracked repo '${resolvedRepo}' (RULE-034)`,
    );
  }
  if (fs.existsSync(resolvedWorktree)) {
    throw new SubagentError('WORKTREE_ERROR', `worktreePath already exists: ${resolvedWorktree}`);
  }

  const baseRef = await resolveWorktreeBaseRef(
    resolvedRepo,
    validateRefName(options.baseRef, 'baseRef'),
    Boolean(options.skipFetch),
    env,
  );

  fs.mkdirSync(path.dirname(resolvedWorktree), { recursive: true, mode: 0o700 });
  const addRes = await runHelperCommand(
    'git',
    ['-C', resolvedRepo, 'worktree', 'add', '-b', options.branch, resolvedWorktree, baseRef],
    { env },
  );
  if (addRes.code !== 0) {
    throw new SubagentError(
      'WORKTREE_ERROR',
      `git worktree add failed for ${options.branch}: ${addRes.stderr || addRes.error || 'unknown error'}`,
    );
  }
  return { worktreePath: resolvedWorktree, branch: options.branch, baseRef };
}

export async function removeTicketWorktree(
  options: {
    repoPath: string;
    worktreePath: string;
    branch?: string;
    deleteBranch?: boolean;
  },
  env: NodeJS.ProcessEnv = process.env,
): Promise<void> {
  const resolvedRepo = path.resolve(options.repoPath);
  const resolvedWorktree = path.resolve(options.worktreePath);

  const removeRes = await runHelperCommand(
    'git',
    ['-C', resolvedRepo, 'worktree', 'remove', '--force', resolvedWorktree],
    { env },
  );
  if (removeRes.code !== 0 && fs.existsSync(resolvedWorktree)) {
    try {
      fs.rmSync(resolvedWorktree, { recursive: true, force: true });
    } catch (error) {
      logErr(`failed to rm lingering worktree ${resolvedWorktree}`, error);
    }
  }

  const pruneRes = await runHelperCommand('git', ['-C', resolvedRepo, 'worktree', 'prune'], { env });
  if (pruneRes.code !== 0) {
    logErr('git worktree prune failed', pruneRes.stderr || pruneRes.error || `code ${pruneRes.code}`);
  }

  if (options.deleteBranch && options.branch) {
    const branchRes = await runHelperCommand('git', ['-C', resolvedRepo, 'branch', '-D', options.branch], { env });
    if (branchRes.code !== 0 && !branchRes.stderr.includes('not found')) {
      logErr(`failed to delete local branch ${options.branch}`, branchRes.stderr || branchRes.error);
    }
  }
}

function resolveContainedPath(rootDir: string, ...segments: string[]): string {
  const resolvedRoot = path.resolve(rootDir);
  const target = path.resolve(resolvedRoot, ...segments);
  if (target !== resolvedRoot && !target.startsWith(`${resolvedRoot}${path.sep}`)) {
    throw new SubagentError(
      'INVALID_INPUT',
      `path '${target}' escapes root '${resolvedRoot}'`,
    );
  }
  return target;
}

function buildTicketWorkerPrompt(params: {
  issue: number;
  slug: string;
  tier: string;
  branch: string;
  worktreePath: string;
  scratchDir: string;
  ownedFiles: readonly string[];
  driverActor: string;
  workerActor: string;
  repo?: string;
  siblings: ReadonlyArray<ActiveSlot>;
}): string {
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
    'Stop at Mode 2 PR-ready (PR open with Refs #' + params.issue + ', step 4 reviews and step 6 tests green) and report status, PR URL, branch, and test summary.',
  ]
    .filter((line) => line.length > 0)
    .join('\n');
}

export async function dispatchTicket(
  options: DispatchTicketOptions,
  runtime: SubagentRuntime = createSubagentRuntime(),
): Promise<DispatchTicketResult> {
  if (runtime.currentDepth >= 1) {
    throw new SubagentError(
      'RECURSION_BLOCKED',
      'owo_dispatch_ticket may only run from the driver (OWO_PI_SUBAGENT=1 workers cannot dispatch nested tickets)',
    );
  }

  const issue = validateIssueNumber(options.issue);
  const slug = sanitizeSlug(options.slug);
  const thinking = mapTierToThinking(options.tier);
  const repoSlug = validateRepoSlug(options.repo);
  const resolvedRepoPath = path.resolve(options.repoPath);
  const ownedFiles = normalizeOwnedFileList(options.ownedFiles, resolvedRepoPath);
  const effectiveFiles = effectiveOwnedFiles(ownedFiles, resolvedRepoPath);

  const branchHandle = resolveBranchHandle(options.branchHandle, runtime.env);
  const hostSlug = defaultHostSlug();
  const driverActor = validateActorId(
    options.driverActor ?? `${branchHandle}@${hostSlug}/pi-driver`,
    'driver',
  );
  const workerActor = validateActorId(
    options.workerActor ?? `${branchHandle}@${hostSlug}/pi-w${issue}-${crypto.randomBytes(3).toString('hex')}`,
    'worker',
  );

  const repoBaseName = path.basename(resolvedRepoPath).replace(/[^A-Za-z0-9._-]/g, '-') || 'repo';
  const branch = `${branchHandle}/${issue}-${slug}`;
  const worktreesRoot = path.resolve(
    options.worktreesRoot ?? path.join(path.dirname(resolvedRepoPath), '.worktrees'),
  );
  const worktreePath = resolveContainedPath(worktreesRoot, `${repoBaseName}-${issue}-${slug}`);
  const scratchpadRoot = path.resolve(
    options.scratchpadRoot ?? path.join(os.tmpdir(), `${repoBaseName}-scratchpad`),
  );
  const scratchDir = resolveContainedPath(scratchpadRoot, `${issue}-${slug}`);

  // Pre-flight guard verification before acquiring claims or reserving slots (PROG-064).
  verifyGuardExtension(runtime.guardExtensionPath);

  // Check exact file-set collision against both runtime active slots and caller-reported siblings.
  const allActive: ActiveSlot[] = [
    ...runtime.activeSlots.values(),
    ...(options.activeTickets ?? []).filter((slot) => !runtime.activeSlots.has(slot.issue)),
  ];
  const collidingIssues: number[] = [];
  const collidingFilesSet = new Set<string>();
  for (const active of allActive) {
    if (active.issue === issue) {
      collidingIssues.push(issue);
      collidingFilesSet.add('*');
      continue;
    }
    const overlaps = hasFileCollision(effectiveFiles, effectiveOwnedFiles(active.ownedFiles, resolvedRepoPath), resolvedRepoPath);
    if (overlaps.length > 0) {
      collidingIssues.push(active.issue);
      for (const overlap of overlaps) {
        collidingFilesSet.add(overlap);
      }
    }
  }
  if (collidingIssues.length > 0) {
    return {
      ok: false,
      status: 'collision',
      code: 'FILE_COLLISION',
      issue,
      thinking,
      collidingWithIssues: collidingIssues.sort((a, b) => a - b),
      collidingFiles: [...collidingFilesSet].sort(),
      error: `file collision with active ticket(s) ${collidingIssues.join(', ')}: ${[...collidingFilesSet].join(', ')}`,
    };
  }

  // Reserve slot synchronously before any async I/O so concurrent calls cannot race.
  runtime.activeSlots.set(issue, {
    issue,
    branch,
    worktreePath,
    ownedFiles: effectiveFiles,
  });

  let claimAcquired = false;
  let worktreeCreated = false;

  const repoArgs = repoSlug ? ['--repo', repoSlug] : [];
  const ttlArgs =
    options.ttlMinutes !== undefined ? ['--ttl', String(options.ttlMinutes)] : [];

  try {
    const claim = await runTicketCli(
      runtime,
      ['claim', String(issue), '--actor', workerActor, '--driver', driverActor, ...ttlArgs, ...repoArgs],
      resolvedRepoPath,
    );
    if (!claim.ok) {
      return {
        ok: false,
        status: claim.code === 'CLAIM_FENCED' ? 'fenced' : 'claim_conflict',
        code: claim.code ?? 'CLAIM_ERROR',
        issue,
        thinking,
        workerActor,
        driverActor,
        claim,
        error: claim.stderr || `ticket.sh claim failed (exit ${claim.exitCode ?? 'null'})`,
      };
    }
    claimAcquired = true;

    await createTicketWorktree(
      {
        repoPath: resolvedRepoPath,
        worktreePath,
        branch,
        baseRef: options.baseRef,
        skipFetch: options.skipFetch,
      },
      runtime.env,
    );
    worktreeCreated = true;

    fs.mkdirSync(scratchDir, { recursive: true, mode: 0o700 });

    const prompt =
      options.prompt ??
      buildTicketWorkerPrompt({
        issue,
        slug,
        tier: String(options.tier),
        branch,
        worktreePath,
        scratchDir,
        ownedFiles,
        driverActor,
        workerActor,
        repo: repoSlug,
        siblings: allActive,
      });

    const rpc = await runPiRpcSession(
      {
        prompt,
        cwd: worktreePath,
        thinking,
        model: options.model,
        depth: runtime.currentDepth + 1,
        timeoutMs: options.timeoutMs ?? DEFAULT_WORKER_TIMEOUT_MS,
        abortGraceMs: options.abortGraceMs,
        termGraceMs: options.termGraceMs,
        settleGraceMs: options.settleGraceMs,
        signal: options.signal,
        extraEnv: {
          ...(options.extraEnv ?? {}),
          OWO_ACTOR: workerActor,
        },
        onEvent: options.onEvent,
      },
      runtime,
    );

    if (!rpc.ok) {
      await cleanupFailedDispatch({
        runtime,
        repoPath: resolvedRepoPath,
        worktreePath,
        branch,
        worktreeCreated,
        claimAcquired,
        issue,
        workerActor,
        repoArgs,
      });
      worktreeCreated = false;
      claimAcquired = false;

      const status =
        rpc.status === 'aborted'
          ? 'aborted'
          : rpc.status === 'timed_out'
            ? 'timed_out'
            : 'failed';
      const code: SubagentErrorCode =
        rpc.status === 'aborted'
          ? 'WORKER_ABORTED'
          : rpc.status === 'timed_out'
            ? 'WORKER_TIMED_OUT'
            : 'WORKER_EXITED_EARLY';

      return {
        ok: false,
        status,
        code,
        issue,
        branch,
        worktreePath,
        scratchDir,
        thinking,
        workerActor,
        driverActor,
        claim,
        rpc,
        error: rpc.error ?? `worker ${status}`,
      };
    }

    // Verify the worker was not fenced mid-run before accepting PR-ready or handing off.
    const verified = await runTicketCli(
      runtime,
      ['verify', String(issue), '--actor', workerActor, ...repoArgs],
      resolvedRepoPath,
    );
    if (!verified.ok) {
      await cleanupFailedDispatch({
        runtime,
        repoPath: resolvedRepoPath,
        worktreePath,
        branch,
        worktreeCreated,
        claimAcquired: false,
        issue,
        workerActor,
        repoArgs,
      });
      worktreeCreated = false;
      return {
        ok: false,
        status: 'fenced',
        code: verified.code ?? 'CLAIM_FENCED',
        issue,
        branch,
        worktreePath,
        scratchDir,
        thinking,
        workerActor,
        driverActor,
        claim,
        rpc,
        error: verified.stderr || 'worker lease lost or fenced before handoff',
      };
    }

    let handoff: ClaimOutcome | undefined;
    if (options.handoffToDriver) {
      handoff = await runTicketCli(
        runtime,
        [
          'handoff',
          String(issue),
          '--driver',
          driverActor,
          '--to',
          driverActor,
          '--reason',
          options.handoffReason ?? 'Mode 2 merge train handoff',
          ...ttlArgs,
          ...repoArgs,
        ],
        resolvedRepoPath,
      );
      if (!handoff.ok) {
        return {
          ok: false,
          status: handoff.code === 'CLAIM_FENCED' ? 'fenced' : 'failed',
          code: handoff.code ?? 'CLAIM_ERROR',
          issue,
          branch,
          worktreePath,
          scratchDir,
          thinking,
          workerActor,
          driverActor,
          claim,
          handoff,
          rpc,
          error: handoff.stderr || 'Mode 2 ticket.sh handoff failed',
        };
      }
    }

    return {
      ok: true,
      status: 'pr_ready',
      issue,
      branch,
      worktreePath,
      scratchDir,
      thinking,
      workerActor,
      driverActor,
      claim,
      handoff,
      rpc,
    };
  } catch (error) {
    await cleanupFailedDispatch({
      runtime,
      repoPath: resolvedRepoPath,
      worktreePath,
      branch,
      worktreeCreated,
      claimAcquired,
      issue,
      workerActor,
      repoArgs,
    });
    const code = error instanceof SubagentError ? error.code : 'WORKTREE_ERROR';
    const message = error instanceof Error ? error.message : String(error);
    return {
      ok: false,
      status: 'failed',
      code,
      issue,
      branch,
      worktreePath,
      scratchDir,
      thinking,
      workerActor,
      driverActor,
      error: message,
    };
  } finally {
    runtime.activeSlots.delete(issue);
  }
}

async function cleanupFailedDispatch(params: {
  runtime: SubagentRuntime;
  repoPath: string;
  worktreePath: string;
  branch: string;
  worktreeCreated: boolean;
  claimAcquired: boolean;
  issue: number;
  workerActor: string;
  repoArgs: string[];
}): Promise<void> {
  if (params.worktreeCreated) {
    await removeTicketWorktree(
      {
        repoPath: params.repoPath,
        worktreePath: params.worktreePath,
        branch: params.branch,
        deleteBranch: true,
      },
      params.runtime.env,
    );
  }
  if (params.claimAcquired) {
    const rel = await runTicketCli(
      params.runtime,
      ['release', String(params.issue), '--actor', params.workerActor, ...params.repoArgs],
      params.repoPath,
    );
    if (!rel.ok) {
      logErr(`failed to release claim for #${params.issue}`, rel.stderr || `code ${rel.exitCode}`);
    }
  }
}

function writeFileAtomically(targetPath: string, content: string): void {
  const dir = path.dirname(targetPath);
  const tmpPath = path.join(dir, `.tmp-${path.basename(targetPath)}-${crypto.randomBytes(4).toString('hex')}`);
  fs.writeFileSync(tmpPath, content, { encoding: 'utf8', mode: 0o600 });
  fs.renameSync(tmpPath, targetPath);
}

function buildReviewPrompt(params: {
  lane: ReviewLaneSpec;
  issue: number;
  slug: string;
  baseRef: string;
  planSummary?: string;
}): string {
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

export async function runReviewFanout(
  options: ReviewFanoutOptions,
  runtime: SubagentRuntime = createSubagentRuntime(),
): Promise<ReviewFanoutResult> {
  const issue = validateIssueNumber(options.issue);
  const slug = sanitizeSlug(options.slug);
  const thinking = mapTierToThinking(options.tier ?? 'Standard');
  const baseRef = validateRefName(options.baseRef ?? 'origin/main', 'baseRef') ?? 'origin/main';
  const resolvedWorkdir = path.resolve(options.workdir);
  const resolvedScratchRoot = path.resolve(options.scratchpadRoot);
  const reviewsDir = resolveContainedPath(resolvedScratchRoot, `${issue}-${slug}`, 'reviews');

  const laneSpecs: ReviewLaneSpec[] = [];
  const requestedLaneIds = options.lanes ?? REVIEW_LANES.map((l) => l.id);
  if (requestedLaneIds.length === 0) {
    throw new SubagentError('INVALID_INPUT', 'at least one review lane is required');
  }
  for (const laneId of requestedLaneIds) {
    const spec = REVIEW_LANE_BY_ID[laneId];
    if (!spec) {
      throw new SubagentError('INVALID_INPUT', `unknown review lane '${String(laneId)}'`);
    }
    if (!laneSpecs.some((existing) => existing.id === spec.id)) {
      laneSpecs.push(spec);
    }
  }

  // Verify guard and nesting depth before creating directories or launching any reviewer (PROG-064).
  verifyGuardExtension(runtime.guardExtensionPath);
  const reviewDepth = runtime.currentDepth + 1;
  if (reviewDepth > MAX_SUBAGENT_DEPTH) {
    throw new SubagentError(
      'RECURSION_BLOCKED',
      `refusing review fan-out at depth ${reviewDepth} (max ${MAX_SUBAGENT_DEPTH})`,
    );
  }

  fs.mkdirSync(reviewsDir, { recursive: true, mode: 0o700 });
  if (fs.lstatSync(reviewsDir).isSymbolicLink()) {
    throw new SubagentError('INVALID_INPUT', `refusing symlinked reviews directory ${reviewsDir}`);
  }

  const laneResults = await Promise.all(
    laneSpecs.map(async (lane): Promise<ReviewLaneResult> => {
      const prompt = buildReviewPrompt({
        lane,
        issue,
        slug,
        baseRef,
        planSummary: options.planSummary,
      });

      const rpc = await runPiRpcSession(
        {
          prompt,
          cwd: resolvedWorkdir,
          thinking,
          model: options.model,
          depth: reviewDepth,
          timeoutMs: options.timeoutMs ?? DEFAULT_REVIEW_TIMEOUT_MS,
          abortGraceMs: options.abortGraceMs,
          termGraceMs: options.termGraceMs,
          settleGraceMs: options.settleGraceMs,
          signal: options.signal,
          extraEnv: options.extraEnv,
        },
        runtime,
      );

      const outputPath = resolveContainedPath(reviewsDir, lane.filename);
      const header = [
        `# Step-4 Review: ${lane.title} (#${issue} ${slug})`,
        `- Lane: \`${lane.id}\``,
        `- Thinking: \`${thinking}\``,
        `- Status: \`${rpc.status}\``,
        `- Duration: \`${rpc.durationMs}ms\``,
        rpc.error ? `- Error: ${rpc.error}` : '',
        '',
        '---',
        '',
      ]
        .filter((line) => line !== '' || true)
        .join('\n');

      const body = rpc.finalText || (rpc.error ? `Review failed: ${rpc.error}\n` : '(no review text emitted)\n');
      writeFileAtomically(outputPath, `${header}${body.endsWith('\n') ? body : `${body}\n`}`);

      const ratchetLines = extractRatchetCandidates(body);
      return {
        lane: lane.id,
        title: lane.title,
        outputPath,
        ok: rpc.ok,
        status: rpc.status,
        durationMs: rpc.durationMs,
        ratchetLines,
        error: rpc.error,
      };
    }),
  );

  const allRatchetLines: string[] = [];
  for (const lane of laneResults) {
    for (const line of lane.ratchetLines) {
      if (!allRatchetLines.includes(line)) {
        allRatchetLines.push(line);
      }
    }
  }

  return {
    ok: laneResults.every((lane) => lane.ok),
    issue,
    thinking,
    reviewsDir,
    lanes: laneResults,
    ratchetLines: allRatchetLines,
  };
}

export async function runDriveLoop<T extends TicketCandidate>(
  options: DriveLoopOptions<T>,
  runtime: SubagentRuntime = createSubagentRuntime(),
): Promise<DriveLoopResult> {
  const maxConcurrency = options.maxConcurrency ?? DEFAULT_MAX_CONCURRENCY;
  if (!Number.isSafeInteger(maxConcurrency) || maxConcurrency < 1 || maxConcurrency > MAX_CONCURRENCY_LIMIT) {
    throw new SubagentError(
      'INVALID_INPUT',
      `maxConcurrency must be in 1..${MAX_CONCURRENCY_LIMIT}, got ${String(maxConcurrency)}`,
    );
  }

  const activeSlots = new Map<number, ActiveSlot>();
  const running = new Map<
    number,
    Promise<{ ticket: T; result: Record<string, unknown> & { ok: boolean; status?: string } }>
  >();
  const attempted = new Set<number>();
  const completed: Array<{ issue: number; result: Record<string, unknown> }> = [];
  const failed: Array<{ issue: number; result: Record<string, unknown> }> = [];
  let lastBlocked: BlockedTicket[] = [];
  let lastHeld: HeldTicket[] = [];
  let handoffChain: Promise<void> = Promise.resolve();

  const enqueueHandoff = (ticket: T, result: Record<string, unknown>): Promise<void> => {
    if (!options.onHandoff) return Promise.resolve();
    const fn = options.onHandoff;
    handoffChain = handoffChain.then(() => fn(ticket, result));
    return handoffChain;
  };

  while (!options.signal?.aborted) {
    const rawCandidates = await options.survey();
    const eligible = rawCandidates.filter((c) => !attempted.has(c.issue) && !activeSlots.has(c.issue));
    const selection = selectDispatchableTickets(eligible, [...activeSlots.values()], maxConcurrency);
    lastBlocked = selection.blocked;
    lastHeld = selection.held;

    for (const ticket of selection.selected) {
      if (options.signal?.aborted) break;
      attempted.add(ticket.issue);
      const siblingsSnapshot = [...activeSlots.values()];
      activeSlots.set(ticket.issue, {
        issue: ticket.issue,
        ownedFiles: effectiveOwnedFiles(ticket.ownedFiles),
      });
      options.onProgress?.({
        kind: 'dispatch',
        issue: ticket.issue,
        detail: `dispatched #${ticket.issue} (${ticket.slug})`,
      });

      const workerPromise = options
        .dispatch(ticket, siblingsSnapshot)
        .catch((error: unknown) => ({
          ok: false,
          status: 'failed',
          error: error instanceof Error ? error.message : String(error),
        }))
        .then((result) => ({ ticket, result }));
      running.set(ticket.issue, workerPromise);
    }

    if (running.size === 0) {
      break;
    }

    // Continuous DAG refill: process the first worker that settles, release its slot, and re-survey immediately.
    const finished = await Promise.race(running.values());
    running.delete(finished.ticket.issue);

    try {
      if (finished.result.ok) {
        await enqueueHandoff(finished.ticket, finished.result);
        completed.push({ issue: finished.ticket.issue, result: finished.result });
        options.onProgress?.({
          kind: 'completed',
          issue: finished.ticket.issue,
          detail: `completed #${finished.ticket.issue}`,
        });
      } else {
        failed.push({ issue: finished.ticket.issue, result: finished.result });
        options.onProgress?.({
          kind: 'failed',
          issue: finished.ticket.issue,
          detail: `failed #${finished.ticket.issue}: ${String(finished.result.error ?? finished.result.status ?? 'unknown')}`,
        });
      }
    } finally {
      activeSlots.delete(finished.ticket.issue);
    }
  }

  if (options.signal?.aborted && running.size > 0) {
    await runtime.processes.shutdownAll();
    const settledRemaining = await Promise.allSettled(running.values());
    for (const entry of settledRemaining) {
      if (entry.status === 'fulfilled') {
        failed.push({ issue: entry.value.ticket.issue, result: entry.value.result });
      }
    }
    running.clear();
    activeSlots.clear();
  }

  await handoffChain;

  return {
    completed,
    failed,
    blocked: lastBlocked,
    held: lastHeld,
    aborted: Boolean(options.signal?.aborted),
  };
}

async function surveyGitHubTickets(
  runtime: SubagentRuntime,
  cwd: string,
  options: { repo?: string; includeOthers: boolean },
): Promise<TicketCandidate[]> {
  const args = ['survey'];
  if (options.includeOthers) args.push('--include-others');
  if (options.repo) args.push('--repo', options.repo);

  const surveyOutcome = await runTicketCli(runtime, args, cwd);
  if (!surveyOutcome.ok) {
    throw new SubagentError(
      'CLAIM_ERROR',
      `ticket.sh survey failed: ${surveyOutcome.stderr || `exit ${surveyOutcome.exitCode}`}`,
    );
  }

  let parsed: unknown;
  try {
    parsed = JSON.parse(surveyOutcome.stdout);
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    throw new SubagentError('CLAIM_ERROR', `ticket.sh survey returned invalid JSON: ${detail}`);
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new SubagentError('CLAIM_ERROR', 'ticket.sh survey returned non-object JSON');
  }

  const record = parsed as Record<string, unknown>;
  const rawIssues = Array.isArray(record.issues) ? record.issues : [];
  const candidates: TicketCandidate[] = [];

  for (const item of rawIssues) {
    if (!item || typeof item !== 'object' || Array.isArray(item)) continue;
    const rec = item as Record<string, unknown>;
    const num = typeof rec.number === 'number' ? rec.number : typeof rec.issue === 'number' ? rec.issue : NaN;
    if (!Number.isSafeInteger(num) || num <= 0) continue;
    if (rec.claimed === true || rec.claim) continue;

    const title = typeof rec.title === 'string' ? rec.title : `ticket-${num}`;
    let body = typeof rec.body === 'string' ? rec.body : '';
    if (!body) {
      const ghArgs = ['issue', 'view', String(num), '--json', 'body,title'];
      if (options.repo) ghArgs.push('-R', options.repo);
      const ghRes = await runHelperCommand('gh', ghArgs, { cwd, env: runtime.env });
      if (ghRes.code === 0 && ghRes.stdout) {
        try {
          const detail = JSON.parse(ghRes.stdout) as Record<string, unknown>;
          if (typeof detail.body === 'string') body = detail.body;
        } catch (error) {
          logErr(`failed to parse gh issue view #${num} JSON`, error);
        }
      }
    }

    const ownedFiles = parseOwnedFilesFromIssueBody(body);
    const slug = sanitizeSlug(title.slice(0, 48).replace(/[^a-zA-Z0-9]+/g, '-').replace(/^-+|-+$/g, '') || `ticket-${num}`);
    const tierMatch = /\bTier:\s*(Small|Standard|Operational|Research)\b/i.exec(body);
    const tier = tierMatch ? tierMatch[1] : 'Standard';
    const blockers = Array.isArray(rec.blockers)
      ? rec.blockers.filter((b): b is number => typeof b === 'number' && Number.isSafeInteger(b) && b > 0)
      : [];

    candidates.push({
      issue: num,
      slug,
      tier,
      ownedFiles,
      blockers,
      title,
      body,
    });
  }

  return candidates;
}

function asStringArray(value: unknown, fieldName: string): string[] {
  if (!Array.isArray(value) || !value.every((v) => typeof v === 'string')) {
    throw new SubagentError('INVALID_INPUT', `${fieldName} must be an array of strings`);
  }
  return value;
}

function resolveCtxCwd(ctx?: PiContext): string {
  if (typeof ctx?.cwd === 'string' && ctx.cwd.trim().length > 0) {
    return ctx.cwd;
  }
  return process.cwd();
}

export default function owoSubagentExtension(pi: PiExtensionAPI): void {
  const runtime = createSubagentRuntime();

  if (typeof pi.registerTool === 'function') {
    pi.registerTool({
      name: 'owo_dispatch_ticket',
      label: 'OwO Dispatch Ticket',
      description:
        'Deterministically claim a ticket, gate exact file-set collisions (RULE-053), create an isolated git worktree (RULE-034), and drive an isolated `pi --mode rpc --no-session` worker with OWO_PI_SUBAGENT=1 and verified owo-guard.ts.',
      parameters: {
        type: 'object',
        required: ['issue', 'slug', 'tier', 'owned_files'],
        properties: {
          issue: { type: 'integer', description: 'GitHub issue number (positive integer).' },
          slug: { type: 'string', description: 'Short kebab-case slug for branch/worktree/scratchpad.' },
          tier: {
            type: 'string',
            enum: ['Small', 'Standard', 'Operational', 'Research'],
            description: 'Ticket tier mapped to Pi thinking effort (Small=low, Standard=medium, Research=high).',
          },
          owned_files: {
            type: 'array',
            items: { type: 'string' },
            description: 'Repo-relative paths owned by this ticket for exact collision gating.',
          },
          prompt: { type: 'string', description: 'Optional worker brief; defaults to structured ticket-runbook prompt.' },
          repo: { type: 'string', description: 'Optional GitHub owner/repo slug.' },
          repo_path: { type: 'string', description: 'Local repository root (defaults to session cwd).' },
          worktrees_root: { type: 'string', description: 'Parent directory for isolated ticket worktrees.' },
          scratchpad_root: { type: 'string', description: 'Scratchpad root directory.' },
          driver_actor: { type: 'string', description: 'Driver actor ID for ticket.sh claim/handoff.' },
          worker_actor: { type: 'string', description: 'Worker actor ID for ticket.sh claim.' },
          branch_handle: { type: 'string', description: 'Branch handle prefix (RULE-033).' },
          base_ref: { type: 'string', description: 'Base git ref (defaults to origin/main -> main -> HEAD).' },
          model: { type: 'string', description: 'Optional Pi model override.' },
          timeout_ms: { type: 'integer', description: 'Worker wall-clock timeout in milliseconds.' },
          handoff_to_driver: {
            type: 'boolean',
            description: 'When true, executes Mode 2 `ticket.sh handoff` to fence worker on PR-ready completion.',
          },
        },
      },
      async execute(_toolCallId, params, signal, _onUpdate, ctx) {
        try {
          const result = await dispatchTicket(
            {
              issue: validateIssueNumber(params.issue),
              slug: sanitizeSlug(params.slug),
              tier: String(params.tier ?? ''),
              ownedFiles: asStringArray(params.owned_files, 'owned_files'),
              prompt: typeof params.prompt === 'string' ? params.prompt : undefined,
              repo: typeof params.repo === 'string' ? params.repo : undefined,
              repoPath: typeof params.repo_path === 'string' ? params.repo_path : resolveCtxCwd(ctx),
              worktreesRoot: typeof params.worktrees_root === 'string' ? params.worktrees_root : undefined,
              scratchpadRoot: typeof params.scratchpad_root === 'string' ? params.scratchpad_root : undefined,
              driverActor: typeof params.driver_actor === 'string' ? params.driver_actor : undefined,
              workerActor: typeof params.worker_actor === 'string' ? params.worker_actor : undefined,
              branchHandle: typeof params.branch_handle === 'string' ? params.branch_handle : undefined,
              baseRef: typeof params.base_ref === 'string' ? params.base_ref : undefined,
              model: typeof params.model === 'string' ? params.model : undefined,
              timeoutMs: typeof params.timeout_ms === 'number' ? params.timeout_ms : undefined,
              handoffToDriver: params.handoff_to_driver === true,
              signal,
            },
            runtime,
          );
          return {
            content: [{ type: 'text', text: JSON.stringify(result, null, 2) }],
            details: result as unknown as Record<string, unknown>,
            isError: !result.ok,
          };
        } catch (error) {
          const detail = error instanceof Error ? error.message : String(error);
          const code = error instanceof SubagentError ? error.code : 'INVALID_INPUT';
          return {
            content: [{ type: 'text', text: JSON.stringify({ ok: false, code, error: detail }) }],
            details: { ok: false, code, error: detail },
            isError: true,
          };
        }
      },
    });

    pi.registerTool({
      name: 'owo_review_fanout',
      label: 'OwO Step-4 Review Fan-Out',
      description:
        'Run Step-4 4-way parallel independent diff reviews (correctness, spec-standards, smallest-fix, blast-radius) in isolated `pi --mode rpc --no-session` processes, writing raw outputs to <scratchpad>/<NN-slug>/reviews/.',
      parameters: {
        type: 'object',
        required: ['issue', 'slug', 'scratchpad_root'],
        properties: {
          issue: { type: 'integer', description: 'GitHub issue number.' },
          slug: { type: 'string', description: 'Ticket slug (<NN-slug>).' },
          tier: {
            type: 'string',
            enum: ['Small', 'Standard', 'Operational', 'Research'],
            description: 'Ticket tier mapped to Pi thinking effort (defaults to Standard=medium).',
          },
          workdir: { type: 'string', description: 'Worktree directory to review (defaults to session cwd).' },
          scratchpad_root: { type: 'string', description: 'Scratchpad root directory.' },
          base_ref: { type: 'string', description: 'Diff base ref (defaults to origin/main).' },
          plan_summary: { type: 'string', description: 'Optional short summary of the ticket plan.' },
          lanes: {
            type: 'array',
            items: {
              type: 'string',
              enum: ['correctness', 'spec-standards', 'smallest-fix', 'blast-radius'],
            },
            description: 'Optional subset of review lanes (defaults to all 4).',
          },
          model: { type: 'string', description: 'Optional Pi model override.' },
          timeout_ms: { type: 'integer', description: 'Per-lane wall-clock timeout in milliseconds.' },
        },
      },
      async execute(_toolCallId, params, signal, _onUpdate, ctx) {
        try {
          if (typeof params.scratchpad_root !== 'string' || params.scratchpad_root.trim().length === 0) {
            throw new SubagentError('INVALID_INPUT', 'scratchpad_root is required');
          }
          const result = await runReviewFanout(
            {
              issue: validateIssueNumber(params.issue),
              slug: sanitizeSlug(params.slug),
              tier: typeof params.tier === 'string' ? params.tier : 'Standard',
              workdir: typeof params.workdir === 'string' ? params.workdir : resolveCtxCwd(ctx),
              scratchpadRoot: params.scratchpad_root,
              baseRef: typeof params.base_ref === 'string' ? params.base_ref : 'origin/main',
              planSummary: typeof params.plan_summary === 'string' ? params.plan_summary : undefined,
              lanes: Array.isArray(params.lanes)
                ? (asStringArray(params.lanes, 'lanes') as ReviewLaneId[])
                : undefined,
              model: typeof params.model === 'string' ? params.model : undefined,
              timeoutMs: typeof params.timeout_ms === 'number' ? params.timeout_ms : undefined,
              signal,
            },
            runtime,
          );
          return {
            content: [{ type: 'text', text: JSON.stringify(result, null, 2) }],
            details: result as unknown as Record<string, unknown>,
            isError: !result.ok,
          };
        } catch (error) {
          const detail = error instanceof Error ? error.message : String(error);
          const code = error instanceof SubagentError ? error.code : 'INVALID_INPUT';
          return {
            content: [{ type: 'text', text: JSON.stringify({ ok: false, code, error: detail }) }],
            details: { ok: false, code, error: detail },
            isError: true,
          };
        }
      },
    });
  }

  if (typeof pi.registerCommand === 'function') {
    pi.registerCommand('owo-drive', {
      description:
        'Drive authored open tickets continuously via Pi RPC workers with file-collision gating and Mode 2 handoffs',
      handler: async (rawArgs, ctx) => {
        if (runtime.currentDepth >= 1) {
          ctx?.ui?.notify?.('/owo-drive is driver-only and cannot run inside an OWO_PI_SUBAGENT=1 worker.', 'error');
          return;
        }
        const parsed = parseDriveCommandArgs(rawArgs);
        if (!parsed.ok) {
          ctx?.ui?.notify?.(`/owo-drive: ${parsed.error}`, 'warning');
          return;
        }

        const cwd = resolveCtxCwd(ctx);
        try {
          if (parsed.dryRun) {
            const candidates = await surveyGitHubTickets(runtime, cwd, {
              repo: parsed.repo,
              includeOthers: parsed.includeOthers,
            });
            const sel = selectDispatchableTickets(candidates, [...runtime.activeSlots.values()], parsed.maxConcurrency);
            ctx?.ui?.notify?.(
              `/owo-drive --dry-run: ready=${sel.selected.map((t) => `#${t.issue}`).join(', ') || 'none'} held=${sel.held.length} blocked=${sel.blocked.length}`,
              'info',
            );
            return;
          }

          const summary = await runDriveLoop(
            {
              maxConcurrency: parsed.maxConcurrency,
              survey: () =>
                surveyGitHubTickets(runtime, cwd, {
                  repo: parsed.repo,
                  includeOthers: parsed.includeOthers,
                }),
              dispatch: (ticket, activeSlots) =>
                dispatchTicket(
                  {
                    issue: ticket.issue,
                    slug: ticket.slug,
                    tier: ticket.tier,
                    ownedFiles: ticket.ownedFiles,
                    repo: parsed.repo,
                    repoPath: cwd,
                    timeoutMs: parsed.timeoutMs,
                    handoffToDriver: true,
                    activeTickets: [...activeSlots],
                  },
                  runtime,
                ),
              onProgress: (ev) => {
                ctx?.ui?.notify?.(`/owo-drive: ${ev.detail}`, ev.kind === 'failed' ? 'error' : 'info');
              },
            },
            runtime,
          );
          ctx?.ui?.notify?.(
            `/owo-drive finished: completed=${summary.completed.length} failed=${summary.failed.length} held=${summary.held.length} blocked=${summary.blocked.length}`,
            summary.failed.length > 0 ? 'warning' : 'info',
          );
        } catch (error) {
          const detail = error instanceof Error ? error.message : String(error);
          ctx?.ui?.notify?.(`/owo-drive failed: ${detail}`, 'error');
        }
      },
    });
  }

  if (typeof pi.on === 'function') {
    pi.on('session_shutdown', async () => {
      await runtime.processes.shutdownAll();
    });
  }
}
