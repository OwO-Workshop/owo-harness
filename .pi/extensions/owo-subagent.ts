// OwO Harness Pi RPC subagent and Step-4 review runner (zero npm dependencies, Node built-ins only).
// Thin entrypoint orchestrating pure scheduling/JSONL core (scripts/lib/js/subagent-core.mjs),
// Pi RPC transport (subagent-rpc.mjs), git worktree isolation (subagent-worktree.mjs), and
// ticket.sh --json / GitHub tracker adapters (subagent-tracker.mjs).

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createStderrLogger } from '../../scripts/lib/js/runtime-helpers.mjs';
import {
  DEFAULT_ABORT_GRACE_MS,
  DEFAULT_MAX_CONCURRENCY,
  DEFAULT_REVIEW_TIMEOUT_MS,
  DEFAULT_SETTLE_GRACE_MS,
  DEFAULT_TERM_GRACE_MS,
  DEFAULT_WORKER_TIMEOUT_MS,
  LfJsonlDecoder,
  MAX_CONCURRENCY_LIMIT,
  MAX_SUBAGENT_DEPTH,
  REVIEW_LANES,
  REVIEW_LANE_BY_ID,
  SubagentError,
  asStringArray,
  buildReviewPrompt,
  buildTicketWorkerPrompt,
  classifyDriveProgress,
  compactDispatchSummary,
  effectiveOwnedFiles,
  extractRatchetCandidates,
  findActiveCollisions,
  formatDriveProgressBar,
  hasFileCollision,
  mapTierToThinking,
  normalizeOwnedFile,
  normalizeOwnedFileList,
  parseDriveCommandArgs,
  parseOwnedFilesFromIssueBody,
  sanitizeSlug,
  selectDispatchableTickets,
  validateActorId,
  validateIssueNumber,
  validateModelName,
  validatePositiveMs,
  validateRefName,
  validateRepoSlug,
  validateSingleLine,
  validateTtlMinutes,
} from '../../scripts/lib/js/subagent-core.mjs';
import {
  ActiveProcessRegistry,
  resolveCurrentDepth,
  runPiRpcSession as runPiRpcSessionImpl,
  verifyGuardExtensionBundle,
  verifySubagentExtensionBundle,
} from '../../scripts/lib/js/subagent-rpc.mjs';
import {
  claimStatusFromCode,
  runTicketCli,
  surveyGitHubTickets,
} from '../../scripts/lib/js/subagent-tracker.mjs';
import {
  assertSafeWritableRoot,
  assertWorktreeOutsideRepo,
  canonicalizePath,
  createTicketWorktree,
  defaultHostSlug,
  isSameOrInsidePath,
  removeTicketWorktree,
  resolveBranchHandle,
  resolveContainedPath,
  writeFileAtomically,
} from '../../scripts/lib/js/subagent-worktree.mjs';

export {
  LfJsonlDecoder,
  classifyDriveProgress,
  formatDriveProgressBar,
  hasFileCollision,
  mapTierToThinking,
  normalizeOwnedFile,
  parseOwnedFilesFromIssueBody,
  selectDispatchableTickets,
  surveyGitHubTickets,
};

type TicketTier = 'Small' | 'Standard' | 'Operational' | 'Research';
type ThinkingLevel = 'low' | 'medium' | 'high';
type ReviewLaneId = 'correctness' | 'spec-standards' | 'smallest-fix' | 'blast-radius';

type SubagentErrorCode =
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

interface ActiveSlot {
  issue: number;
  branch?: string;
  worktreePath?: string;
  ownedFiles: string[];
}

interface TicketCandidate {
  issue: number;
  slug: string;
  tier: TicketTier | string;
  ownedFiles: string[];
  blockers?: number[];
  title?: string;
  body?: string;
  [key: string]: unknown;
}

interface HeldTicket {
  issue: number;
  reason: 'file_collision' | 'concurrency_limit';
  collidingWithIssues: number[];
  collidingFiles: string[];
}

interface BlockedTicket {
  issue: number;
  blockers: number[];
}

interface PiRpcSessionOptions {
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

interface PiRpcResult {
  ok: boolean;
  status: 'completed' | 'aborted' | 'timed_out' | 'failed';
  errorCode?: SubagentErrorCode;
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

interface ClaimOutcome {
  ok: boolean;
  code?: 'CLAIM_CONFLICT' | 'CLAIM_FENCED' | 'CLAIM_ERROR';
  exitCode: number | null;
  epoch?: number;
  expiresAt?: string | null;
  data?: Record<string, unknown>;
  stdout: string;
  stderr: string;
}

interface DispatchTicketOptions {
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

interface DispatchTicketResult {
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

interface ReviewFanoutOptions {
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

interface ReviewLaneResult {
  lane: ReviewLaneId;
  title: string;
  outputPath: string;
  ok: boolean;
  status: PiRpcResult['status'];
  durationMs: number;
  ratchetLines: string[];
  error?: string;
}

interface ReviewFanoutResult {
  ok: boolean;
  issue: number;
  thinking: ThinkingLevel;
  reviewsDir: string;
  lanes: ReviewLaneResult[];
  ratchetLines: string[];
}

interface DriveLoopOptions<T extends TicketCandidate = TicketCandidate> {
  survey: (attempted: ReadonlySet<number>) => Promise<T[]>;
  dispatch: (
    ticket: T,
    activeSlots: ReadonlyArray<ActiveSlot>,
  ) => Promise<Record<string, unknown> & { ok: boolean; status?: string }>;
  onHandoff?: (ticket: T, result: Record<string, unknown>) => Promise<void>;
  maxConcurrency?: number;
  signal?: AbortSignal;
  onProgress?: (event: { kind: string; issue?: number; detail: string }) => void | Promise<void>;
}

interface DriveLoopResult {
  completed: Array<{ issue: number; result: Record<string, unknown> }>;
  failed: Array<{ issue: number; result: Record<string, unknown> }>;
  blocked: BlockedTicket[];
  held: HeldTicket[];
  aborted: boolean;
}

interface SubagentRuntimeOptions {
  piBin?: string;
  ticketScriptPath?: string;
  guardExtensionPath?: string;
  subagentExtensionPath?: string;
  currentDepth?: number;
  env?: NodeJS.ProcessEnv;
}

interface SubagentRuntime {
  piBin: string;
  ticketScriptPath: string;
  guardExtensionPath: string;
  subagentExtensionPath: string;
  currentDepth: number;
  env: NodeJS.ProcessEnv;
  activeSlots: Map<number, ActiveSlot>;
  processes: InstanceType<typeof ActiveProcessRegistry>;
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

const currentFilePath = fileURLToPath(import.meta.url);
const currentDir = path.dirname(currentFilePath);
const pluginRoot = path.resolve(currentDir, '../..');
const defaultGuardExtensionPath = path.join(pluginRoot, '.pi', 'extensions', 'owo-guard.ts');
const defaultTicketScriptPath = path.join(pluginRoot, 'tools', 'ticket', 'ticket.sh');
/** Random byte length appended to default worker actor IDs to guarantee uniqueness across parallel dispatches. */
const WORKER_ACTOR_SUFFIX_BYTES = 3;
/** Owner-only permissions for per-ticket scratchpad and reviews directories. */
const PRIVATE_DIR_MODE = 0o700;
const logErr = createStderrLogger('owo-subagent');

function resolveCtxCwd(ctx?: PiContext): string {
  if (typeof ctx?.cwd === 'string' && ctx.cwd.trim().length > 0) {
    return ctx.cwd;
  }
  return process.cwd();
}

/** Collects `issue:<n>` / `pr:<n>` keys from a `ticket.sh survey` snapshot. */
function driveSurveyKeys(survey: { issues?: unknown; prs?: unknown }): string[] {
  const keys: string[] = [];
  const take = (kind: 'issue' | 'pr', rows: unknown): void => {
    if (!Array.isArray(rows)) return;
    for (const row of rows) {
      if (!row || typeof row !== 'object' || Array.isArray(row)) continue;
      const num = (row as { number?: unknown }).number;
      if (typeof num === 'number' && Number.isSafeInteger(num) && num > 0) {
        keys.push(`${kind}:${num}`);
      }
    }
  };
  take('issue', survey.issues);
  take('pr', survey.prs);
  return keys;
}

/** Loads unfiltered `ticket.sh survey` JSON and fails closed on transport or parse errors (`RULE-018`). */
async function loadDriveSurvey(
  runtime: SubagentRuntime,
  cwd: string,
  options: { repo?: string; includeOthers?: boolean },
): Promise<Record<string, unknown>> {
  const args = ['survey'];
  if (options.includeOthers) args.push('--include-others');
  if (options.repo) args.push('--repo', options.repo);
  const outcome = await runTicketCli(runtime, args, cwd);
  if (!outcome.ok) {
    throw new SubagentError(
      'CLAIM_ERROR',
      `ticket.sh survey failed: ${outcome.stderr || `exit ${outcome.exitCode}`}`,
    );
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(outcome.stdout);
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    throw new SubagentError('CLAIM_ERROR', `ticket.sh survey returned invalid JSON: ${detail}`, {
      cause: error,
    });
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new SubagentError('CLAIM_ERROR', 'ticket.sh survey returned non-object JSON');
  }
  return parsed as Record<string, unknown>;
}

/** Emits the 4-state drive progress bar through `ctx.ui.notify`. */
async function notifyDriveProgress(
  runtime: SubagentRuntime,
  cwd: string,
  ctx: PiContext | undefined,
  state: { startKeys: string[] | null },
  options: { repo?: string; includeOthers?: boolean },
): Promise<void> {
  const survey = await loadDriveSurvey(runtime, cwd, options);
  if (state.startKeys === null) {
    state.startKeys = driveSurveyKeys(survey);
  }
  const classified = classifyDriveProgress({
    survey,
    startKeys: state.startKeys,
    activeIssueNumbers: [...runtime.activeSlots.keys()],
  });
  ctx?.ui?.notify?.(formatDriveProgressBar(classified), 'info');
}

/** Builds a `SubagentRuntime` binding binaries, extension paths, depth, env, active slots, and process registry. */
export function createSubagentRuntime(options: SubagentRuntimeOptions = {}): SubagentRuntime {
  const env = options.env ?? process.env;
  return {
    piBin: options.piBin ?? env.OWO_PI_BIN ?? 'pi',
    ticketScriptPath: options.ticketScriptPath ?? defaultTicketScriptPath,
    guardExtensionPath: options.guardExtensionPath ?? defaultGuardExtensionPath,
    subagentExtensionPath: options.subagentExtensionPath ?? currentFilePath,
    currentDepth: options.currentDepth ?? resolveCurrentDepth(env),
    env,
    activeSlots: new Map<number, ActiveSlot>(),
    processes: new ActiveProcessRegistry(),
  };
}

/** Spawns an isolated `pi --mode rpc` session via `scripts/lib/js/subagent-rpc.mjs`. */
export function runPiRpcSession(
  options: PiRpcSessionOptions,
  runtime: SubagentRuntime = createSubagentRuntime(),
): Promise<PiRpcResult> {
  return runPiRpcSessionImpl(options, runtime) as Promise<PiRpcResult>;
}

/** Removes an orphan worktree/branch and releases the worker's ticket claim (unless already fenced). */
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
      pluginRoot,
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

/** Validates inputs, gates collisions, acquires a `--json` lease, creates an isolated worktree, runs a Pi RPC worker, and verifies/hands off the lease. */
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

  // Validate all inputs and filesystem boundaries before acquiring remote claims or reserving slots (PROG-064).
  const issue = validateIssueNumber(options.issue);
  const slug = sanitizeSlug(options.slug);
  const thinking = mapTierToThinking(options.tier) as ThinkingLevel;
  const repoSlug = validateRepoSlug(options.repo);
  const baseRef = validateRefName(options.baseRef, 'baseRef');
  const model = validateModelName(options.model);
  const ttlMinutes = validateTtlMinutes(options.ttlMinutes);
  const timeoutMs = validatePositiveMs(options.timeoutMs, DEFAULT_WORKER_TIMEOUT_MS, 'timeoutMs');
  const abortGraceMs = validatePositiveMs(options.abortGraceMs, DEFAULT_ABORT_GRACE_MS, 'abortGraceMs');
  const termGraceMs = validatePositiveMs(options.termGraceMs, DEFAULT_TERM_GRACE_MS, 'termGraceMs');
  const settleGraceMs = validatePositiveMs(options.settleGraceMs, DEFAULT_SETTLE_GRACE_MS, 'settleGraceMs');
  const handoffReason = validateSingleLine(options.handoffReason ?? 'Mode 2 merge train handoff', 'handoffReason');

  const resolvedRepoPath = canonicalizePath(options.repoPath);
  const ownedFiles = normalizeOwnedFileList(options.ownedFiles, resolvedRepoPath);
  const effectiveFiles = effectiveOwnedFiles(ownedFiles, resolvedRepoPath);

  const branchHandle = resolveBranchHandle(options.branchHandle, runtime.env, logErr);
  const hostSlug = defaultHostSlug(logErr);
  const driverActor = validateActorId(
    options.driverActor ?? `${branchHandle}@${hostSlug}/pi-driver`,
    'driver',
  );
  const workerActor = validateActorId(
    options.workerActor ??
      `${branchHandle}@${hostSlug}/pi-w${issue}-${crypto.randomBytes(WORKER_ACTOR_SUFFIX_BYTES).toString('hex')}`,
    'worker',
  );

  const repoBaseName = path.basename(resolvedRepoPath).replace(/[^A-Za-z0-9._-]/g, '-') || 'repo';
  const branch = `${branchHandle}/${issue}-${slug}`;
  const worktreesRoot = assertSafeWritableRoot(
    options.worktreesRoot ?? path.join(path.dirname(resolvedRepoPath), '.worktrees'),
    'worktreesRoot',
    runtime.env,
    pluginRoot,
  );
  const worktreePath = resolveContainedPath(worktreesRoot, `${repoBaseName}-${issue}-${slug}`);
  assertWorktreeOutsideRepo(resolvedRepoPath, worktreePath, runtime.env, pluginRoot);
  if (fs.existsSync(worktreePath)) {
    throw new SubagentError('WORKTREE_ERROR', `worktreePath already exists: ${worktreePath}`);
  }

  const scratchpadRoot = assertSafeWritableRoot(
    options.scratchpadRoot ?? path.join(os.tmpdir(), `${repoBaseName}-scratchpad`),
    'scratchpadRoot',
    runtime.env,
    pluginRoot,
  );
  const scratchDir = resolveContainedPath(scratchpadRoot, `${issue}-${slug}`);

  verifyGuardExtensionBundle(runtime.guardExtensionPath);
  verifySubagentExtensionBundle(runtime.subagentExtensionPath);

  const allActive: ActiveSlot[] = [
    ...runtime.activeSlots.values(),
    ...(options.activeTickets ?? []).filter((slot) => !runtime.activeSlots.has(slot.issue)),
  ];
  const { collidingWithIssues, collidingFiles } = findActiveCollisions(
    issue,
    effectiveFiles,
    allActive,
    resolvedRepoPath,
  );
  if (collidingWithIssues.length > 0) {
    return {
      ok: false,
      status: 'collision',
      code: 'FILE_COLLISION',
      issue,
      thinking,
      collidingWithIssues,
      collidingFiles,
      error: `file collision with active ticket(s) ${collidingWithIssues.join(', ')}: ${collidingFiles.join(', ')}`,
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
  let claim: ClaimOutcome | undefined;

  const repoArgs = repoSlug ? ['--repo', repoSlug] : [];
  const ttlArgs = ttlMinutes !== undefined ? ['--ttl', String(ttlMinutes)] : [];
  const baseFields = {
    issue,
    branch,
    worktreePath,
    scratchDir,
    thinking,
    workerActor,
    driverActor,
  };

  const failDispatch = async (details: {
    status: DispatchTicketResult['status'];
    code: SubagentErrorCode;
    error: string;
    releaseClaim: boolean;
    rpc?: PiRpcResult;
    handoff?: ClaimOutcome;
  }): Promise<DispatchTicketResult> => {
    await cleanupFailedDispatch({
      runtime,
      repoPath: resolvedRepoPath,
      worktreePath,
      branch,
      worktreeCreated,
      claimAcquired: details.releaseClaim && claimAcquired,
      issue,
      workerActor,
      repoArgs,
    });
    worktreeCreated = false;
    claimAcquired = false;
    return {
      ok: false,
      status: details.status,
      code: details.code,
      ...baseFields,
      claim,
      handoff: details.handoff,
      rpc: details.rpc,
      error: details.error,
    };
  };

  try {
    claim = (await runTicketCli(
      runtime,
      ['claim', String(issue), '--actor', workerActor, '--driver', driverActor, ...ttlArgs, ...repoArgs],
      resolvedRepoPath,
    )) as ClaimOutcome;
    if (!claim.ok) {
      return {
        ok: false,
        status: claimStatusFromCode(claim.code),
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
        baseRef,
        skipFetch: options.skipFetch,
      },
      runtime.env,
      pluginRoot,
    );
    worktreeCreated = true;

    fs.mkdirSync(scratchDir, { recursive: true, mode: PRIVATE_DIR_MODE });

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
        model,
        depth: runtime.currentDepth + 1,
        timeoutMs,
        abortGraceMs,
        termGraceMs,
        settleGraceMs,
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
      const status =
        rpc.status === 'aborted'
          ? 'aborted'
          : rpc.status === 'timed_out'
            ? 'timed_out'
            : 'failed';
      return failDispatch({
        status,
        code: rpc.errorCode ?? 'WORKER_EXITED_EARLY',
        error: rpc.error ?? `worker ${status}`,
        releaseClaim: true,
        rpc,
      });
    }

    // Verify the worker was not fenced mid-run before accepting PR-ready or handing off.
    const verified = (await runTicketCli(
      runtime,
      ['verify', String(issue), '--actor', workerActor, ...repoArgs],
      resolvedRepoPath,
    )) as ClaimOutcome;
    if (!verified.ok) {
      return failDispatch({
        status: claimStatusFromCode(verified.code),
        code: verified.code ?? 'CLAIM_FENCED',
        error: verified.stderr || 'worker lease lost or fenced before handoff',
        releaseClaim: false,
        rpc,
      });
    }

    let handoff: ClaimOutcome | undefined;
    if (options.handoffToDriver) {
      handoff = (await runTicketCli(
        runtime,
        [
          'handoff',
          String(issue),
          '--driver',
          driverActor,
          '--to',
          driverActor,
          `--reason=${handoffReason ?? 'Mode 2 merge train handoff'}`,
          ...ttlArgs,
          ...repoArgs,
        ],
        resolvedRepoPath,
      )) as ClaimOutcome;
      if (!handoff.ok) {
        return failDispatch({
          status: claimStatusFromCode(handoff.code),
          code: handoff.code ?? 'CLAIM_ERROR',
          error: handoff.stderr || 'Mode 2 ticket.sh handoff failed',
          releaseClaim: handoff.code !== 'CLAIM_FENCED',
          rpc,
          handoff,
        });
      }
    }

    return {
      ok: true,
      status: 'pr_ready',
      ...baseFields,
      claim,
      handoff,
      rpc,
    };
  } catch (error) {
    const code = (error instanceof SubagentError ? error.code : 'WORKTREE_ERROR') as SubagentErrorCode;
    const message = error instanceof Error ? error.message : String(error);
    return failDispatch({
      status: 'failed',
      code,
      error: message,
      releaseClaim: true,
    });
  } finally {
    runtime.activeSlots.delete(issue);
  }
}

/** Runs Step-4 independent diff review lanes in parallel depth-2 Pi RPC workers and writes atomic markdown files (`INV-7`). */
export async function runReviewFanout(
  options: ReviewFanoutOptions,
  runtime: SubagentRuntime = createSubagentRuntime(),
): Promise<ReviewFanoutResult> {
  // Validate all inputs, guard, and depth before creating directories or spawning reviewers (PROG-064).
  const issue = validateIssueNumber(options.issue);
  const slug = sanitizeSlug(options.slug);
  const thinking = mapTierToThinking(options.tier ?? 'Standard') as ThinkingLevel;
  const baseRef = validateRefName(options.baseRef ?? 'origin/main', 'baseRef') ?? 'origin/main';
  const model = validateModelName(options.model);
  const timeoutMs = validatePositiveMs(options.timeoutMs, DEFAULT_REVIEW_TIMEOUT_MS, 'timeoutMs');
  const abortGraceMs = validatePositiveMs(options.abortGraceMs, DEFAULT_ABORT_GRACE_MS, 'abortGraceMs');
  const termGraceMs = validatePositiveMs(options.termGraceMs, DEFAULT_TERM_GRACE_MS, 'termGraceMs');
  const settleGraceMs = validatePositiveMs(options.settleGraceMs, DEFAULT_SETTLE_GRACE_MS, 'settleGraceMs');
  const resolvedWorkdir = path.resolve(options.workdir);
  const resolvedScratchRoot = assertSafeWritableRoot(
    options.scratchpadRoot,
    'scratchpadRoot',
    runtime.env,
    pluginRoot,
  );
  const reviewsDir = resolveContainedPath(resolvedScratchRoot, `${issue}-${slug}`, 'reviews');

  const requestedLaneIds = options.lanes ?? REVIEW_LANES.map((l) => l.id as ReviewLaneId);
  if (requestedLaneIds.length === 0) {
    throw new SubagentError('INVALID_INPUT', 'at least one review lane is required');
  }
  const laneSpecs: Array<(typeof REVIEW_LANES)[number]> = [];
  for (const laneId of requestedLaneIds) {
    const spec = REVIEW_LANE_BY_ID[laneId];
    if (!spec) {
      throw new SubagentError('INVALID_INPUT', `unknown review lane '${String(laneId)}'`);
    }
    if (!laneSpecs.some((existing) => existing.id === spec.id)) {
      laneSpecs.push(spec);
    }
  }

  verifyGuardExtensionBundle(runtime.guardExtensionPath);
  if (runtime.currentDepth >= MAX_SUBAGENT_DEPTH) {
    throw new SubagentError(
      'RECURSION_BLOCKED',
      `refusing review fan-out at depth ${runtime.currentDepth + 1} (max ${MAX_SUBAGENT_DEPTH})`,
    );
  }
  // Review workers are always leaf read-only sessions (depth = MAX_SUBAGENT_DEPTH, loading owo-guard.ts only).
  const reviewDepth = MAX_SUBAGENT_DEPTH;

  const canonicalBefore = canonicalizePath(reviewsDir);
  if (!isSameOrInsidePath(canonicalBefore, resolvedScratchRoot)) {
    throw new SubagentError('INVALID_INPUT', `refusing symlinked path outside scratchpadRoot: ${reviewsDir}`);
  }
  fs.mkdirSync(reviewsDir, { recursive: true, mode: PRIVATE_DIR_MODE });
  const realScratchRoot = fs.realpathSync(resolvedScratchRoot);
  const realReviewsDir = fs.realpathSync(reviewsDir);
  if (fs.lstatSync(reviewsDir).isSymbolicLink() || !isSameOrInsidePath(realReviewsDir, realScratchRoot)) {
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

      const outputPath = resolveContainedPath(realReviewsDir, lane.filename);
      try {
        const rpc = await runPiRpcSession(
          {
            prompt,
            cwd: resolvedWorkdir,
            thinking,
            model,
            depth: reviewDepth,
            timeoutMs,
            abortGraceMs,
            termGraceMs,
            settleGraceMs,
            signal: options.signal,
            extraEnv: options.extraEnv,
          },
          runtime,
        );

        const headerLines = [
          `# Step-4 Review: ${lane.title} (#${issue} ${slug})`,
          `- Lane: \`${lane.id}\``,
          `- Thinking: \`${thinking}\``,
          `- Status: \`${rpc.status}\``,
          `- Duration: \`${rpc.durationMs}ms\``,
          ...(rpc.error ? [`- Error: ${rpc.error}`] : []),
          '',
          '---',
          '',
        ];
        const header = `${headerLines.join('\n')}\n`;
        const body = rpc.finalText || (rpc.error ? `Review failed: ${rpc.error}\n` : '(no review text emitted)\n');
        writeFileAtomically(outputPath, `${header}${body.endsWith('\n') ? body : `${body}\n`}`, logErr);

        return {
          lane: lane.id as ReviewLaneId,
          title: lane.title,
          outputPath,
          ok: rpc.ok,
          status: rpc.status,
          durationMs: rpc.durationMs,
          ratchetLines: extractRatchetCandidates(body),
          error: rpc.error,
        };
      } catch (error) {
        const detail = error instanceof Error ? error.message : String(error);
        logErr(`review lane ${lane.id} failed`, error);
        return {
          lane: lane.id as ReviewLaneId,
          title: lane.title,
          outputPath,
          ok: false,
          status: 'failed',
          durationMs: 0,
          ratchetLines: [],
          error: detail,
        };
      }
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
    reviewsDir: realReviewsDir,
    lanes: laneResults,
    ratchetLines: allRatchetLines,
  };
}

/** Drives ready tickets continuously via `Promise.race` DAG refill without wave barriers, draining active children on abort. */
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

  const loopSlots = new Map<number, ActiveSlot>();
  const running = new Map<
    number,
    Promise<{ ticket: T; result: Record<string, unknown> & { ok: boolean; status?: string } }>
  >();
  const attempted = new Set<number>();
  const completed: Array<{ issue: number; result: Record<string, unknown> }> = [];
  const failed: Array<{ issue: number; result: Record<string, unknown> }> = [];
  let lastBlocked: BlockedTicket[] = [];
  let lastHeld: HeldTicket[] = [];

  const mergedActiveSlots = (): ActiveSlot[] => {
    const merged = new Map<number, ActiveSlot>(runtime.activeSlots);
    for (const [issueNum, slot] of loopSlots) {
      merged.set(issueNum, slot);
    }
    return [...merged.values()];
  };

  let abortWakeResolve: (() => void) | null = null;
  const abortWakePromise = new Promise<'aborted'>((res) => {
    abortWakeResolve = () => res('aborted');
  });
  const onAbort = (): void => {
    void runtime.processes.shutdownAll();
    abortWakeResolve?.();
  };
  if (options.signal?.aborted) {
    onAbort();
  } else {
    options.signal?.addEventListener('abort', onAbort, { once: true });
  }

  try {
    while (!options.signal?.aborted) {
      const rawCandidates = await options.survey(attempted);
      const activeSnapshot = mergedActiveSlots();
      const activeIds = new Set(activeSnapshot.map((s) => s.issue));
      const eligible = rawCandidates.filter((c) => !attempted.has(c.issue) && !activeIds.has(c.issue));
      const selection = selectDispatchableTickets(eligible, activeSnapshot, maxConcurrency);
      lastBlocked = selection.blocked as BlockedTicket[];
      lastHeld = selection.held as HeldTicket[];

      for (const ticket of selection.selected as T[]) {
        if (options.signal?.aborted) break;
        attempted.add(ticket.issue);
        const siblingsSnapshot = mergedActiveSlots();
        loopSlots.set(ticket.issue, {
          issue: ticket.issue,
          ownedFiles: effectiveOwnedFiles(ticket.ownedFiles),
        });
        await options.onProgress?.({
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

      const raceResult = await Promise.race([...running.values(), abortWakePromise]);
      if (raceResult === 'aborted') {
        break;
      }

      running.delete(raceResult.ticket.issue);
      try {
        if (raceResult.result.ok) {
          if (options.onHandoff) {
            try {
              await options.onHandoff(raceResult.ticket, raceResult.result);
              completed.push({ issue: raceResult.ticket.issue, result: raceResult.result });
              await options.onProgress?.({
                kind: 'completed',
                issue: raceResult.ticket.issue,
                detail: `completed #${raceResult.ticket.issue}`,
              });
            } catch (error) {
              const detail = error instanceof Error ? error.message : String(error);
              failed.push({
                issue: raceResult.ticket.issue,
                result: { ...raceResult.result, ok: false, status: 'failed', error: detail },
              });
              await options.onProgress?.({
                kind: 'failed',
                issue: raceResult.ticket.issue,
                detail: `handoff failed #${raceResult.ticket.issue}: ${detail}`,
              });
            }
          } else {
            completed.push({ issue: raceResult.ticket.issue, result: raceResult.result });
            await options.onProgress?.({
              kind: 'completed',
              issue: raceResult.ticket.issue,
              detail: `completed #${raceResult.ticket.issue}`,
            });
          }
        } else {
          failed.push({ issue: raceResult.ticket.issue, result: raceResult.result });
          await options.onProgress?.({
            kind: 'failed',
            issue: raceResult.ticket.issue,
            detail: `failed #${raceResult.ticket.issue}: ${String(raceResult.result.error ?? raceResult.result.status ?? 'unknown')}`,
          });
        }
      } finally {
        loopSlots.delete(raceResult.ticket.issue);
      }
    }
  } finally {
    options.signal?.removeEventListener('abort', onAbort);
    if (running.size > 0) {
      await runtime.processes.shutdownAll();
      const settledRemaining = await Promise.allSettled(running.values());
      for (const entry of settledRemaining) {
        if (entry.status === 'fulfilled') {
          if (entry.value.result.ok) {
            completed.push({ issue: entry.value.ticket.issue, result: entry.value.result });
          } else {
            failed.push({ issue: entry.value.ticket.issue, result: entry.value.result });
          }
        }
      }
      running.clear();
    }
    loopSlots.clear();
  }

  return {
    completed,
    failed,
    blocked: lastBlocked,
    held: lastHeld,
    aborted: Boolean(options.signal?.aborted),
  };
}

export default function owoSubagentExtension(
  pi: PiExtensionAPI,
  runtimeOverride?: SubagentRuntime,
): void {
  const runtime = runtimeOverride ?? createSubagentRuntime();

  if (typeof pi.registerTool === 'function') {
    if (runtime.currentDepth === 0) {
      pi.registerTool({
        name: 'owo_dispatch_ticket',
        label: 'OwO Dispatch Ticket',
        description:
          'Deterministically claim a ticket, gate exact file-set collisions (RULE-053), create an isolated git worktree (RULE-034), and drive an isolated `pi --mode rpc --no-session --no-extensions` worker with OWO_PI_SUBAGENT=1 and verified owo-guard.ts.',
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
            skip_fetch: { type: 'boolean', description: 'Skip git fetch origin before worktree creation.' },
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
                skipFetch: params.skip_fetch === true,
                handoffToDriver: params.handoff_to_driver === true,
                signal,
              },
              runtime,
            );
            const compact = compactDispatchSummary(result);
            return {
              content: [{ type: 'text', text: JSON.stringify(compact, null, 2) }],
              details: compact,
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

    if (runtime.currentDepth < MAX_SUBAGENT_DEPTH) {
      pi.registerTool({
        name: 'owo_review_fanout',
        label: 'OwO Step-4 Review Fan-Out',
        description:
          'Run Step-4 4-way parallel independent diff reviews (correctness, spec-standards, smallest-fix, blast-radius) in isolated `pi --mode rpc --no-session --no-extensions` processes, writing raw outputs to <scratchpad>/<NN-slug>/reviews/.',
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
  }

  if (typeof pi.registerCommand === 'function' && runtime.currentDepth === 0) {
    pi.registerCommand('owo-drive', {
      description:
        'Drive authored open tickets continuously via Pi RPC workers with file-collision gating and Mode 2 handoffs',
      handler: async (rawArgs, ctx) => {
        const parsed = parseDriveCommandArgs(rawArgs);
        if (!parsed.ok) {
          ctx?.ui?.notify?.(`/owo-drive: ${parsed.error}`, 'warning');
          return;
        }

        const cwd = resolveCtxCwd(ctx);
        const branchHandle = resolveBranchHandle(undefined, runtime.env, logErr);
        const driverActor = validateActorId(`${branchHandle}@${defaultHostSlug(logErr)}/pi-driver`, 'driver');
        const repoArgs = parsed.repo ? ['--repo', parsed.repo] : [];
        const progressState = { startKeys: null as string[] | null };
        const surveyOptions = { repo: parsed.repo, includeOthers: parsed.includeOthers };

        try {
          if (parsed.dryRun) {
            await notifyDriveProgress(runtime, cwd, ctx, progressState, surveyOptions);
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

          await notifyDriveProgress(runtime, cwd, ctx, progressState, surveyOptions);
          const summary = await runDriveLoop(
            {
              maxConcurrency: parsed.maxConcurrency,
              survey: async (attempted) => {
                await notifyDriveProgress(runtime, cwd, ctx, progressState, surveyOptions);
                return surveyGitHubTickets(runtime, cwd, {
                  repo: parsed.repo,
                  includeOthers: parsed.includeOthers,
                  skipIssues: attempted,
                }) as Promise<TicketCandidate[]>;
              },
              dispatch: (ticket, activeSlots) =>
                dispatchTicket(
                  {
                    issue: ticket.issue,
                    slug: ticket.slug,
                    tier: ticket.tier,
                    ownedFiles: ticket.ownedFiles,
                    repo: parsed.repo,
                    repoPath: cwd,
                    driverActor,
                    timeoutMs: parsed.timeoutMs,
                    handoffToDriver: false,
                    activeTickets: [...activeSlots],
                  },
                  runtime,
                ) as unknown as Promise<Record<string, unknown> & { ok: boolean; status?: string }>,
              onHandoff: async (ticket, result) => {
                const outcome = await runTicketCli(
                  runtime,
                  [
                    'handoff',
                    String(ticket.issue),
                    '--driver',
                    driverActor,
                    '--to',
                    driverActor,
                    '--reason=Mode 2 merge train handoff',
                    ...repoArgs,
                  ],
                  cwd,
                );
                if (!outcome.ok) {
                  const worktreePath = typeof result.worktreePath === 'string' ? result.worktreePath : '';
                  const branch = typeof result.branch === 'string' ? result.branch : '';
                  const workerActor = typeof result.workerActor === 'string' ? result.workerActor : '';
                  await cleanupFailedDispatch({
                    runtime,
                    repoPath: cwd,
                    worktreePath,
                    branch,
                    worktreeCreated: worktreePath.length > 0,
                    claimAcquired: outcome.code !== 'CLAIM_FENCED' && workerActor.length > 0,
                    issue: ticket.issue,
                    workerActor,
                    repoArgs,
                  });
                  throw new SubagentError(
                    outcome.code ?? 'CLAIM_ERROR',
                    outcome.stderr || `ticket.sh handoff failed for #${ticket.issue}`,
                  );
                }
              },
              onProgress: async (ev) => {
                ctx?.ui?.notify?.(`/owo-drive: ${ev.detail}`, ev.kind === 'failed' ? 'error' : 'info');
                await notifyDriveProgress(runtime, cwd, ctx, progressState, surveyOptions);
              },
            },
            runtime,
          );
          await notifyDriveProgress(runtime, cwd, ctx, progressState, surveyOptions);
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
