// Ticket CLI (--json contract) and GitHub survey adapter for .pi/extensions/owo-subagent.ts.
// Parses structured JSON from ticket.sh claim|handoff|renew|verify|release --json directly
// and fails closed on malformed or incomplete responses without prose regex scraping.

import { createStderrLogger, isExecutableFile, runBoundedCommand } from './runtime-helpers.mjs';
import {
  DEFAULT_CMD_TIMEOUT_MS,
  MAX_HELPER_OUTPUT_BYTES,
  SubagentError,
  parseOwnedFilesFromIssueBody,
  sanitizeSlug,
} from './subagent-core.mjs';

/** Subcommands of `ticket.sh` that accept `--json` and emit structured lease envelopes. */
const JSON_TICKET_SUBCOMMANDS = new Set(['claim', 'handoff', 'renew', 'release', 'verify']);

/** Value-taking options on `ticket.sh` so flag detection never conflates an option value (e.g. `--reason --json`) with `--json`. */
const TICKET_VALUE_FLAGS = new Set(['--actor', '--driver', '--to', '--reason', '--ttl', '--repo']);

/** Maximum prefix length taken from a GitHub issue title when deriving a fallback branch slug. */
const MAX_TITLE_SLUG_CHARS = 48;

const logTrackerErr = createStderrLogger('owo-subagent');

/** Maps `ticket.sh` exit codes (`3` conflict, `5` fenced, else transport/CLI error) to `SubagentErrorCode`. */
function mapTicketExitCode(code) {
  if (code === 3) return 'CLAIM_CONFLICT';
  if (code === 5) return 'CLAIM_FENCED';
  return 'CLAIM_ERROR';
}

/** Maps a `ClaimOutcome` error code to the corresponding `DispatchTicketResult.status`. */
export function claimStatusFromCode(code) {
  if (code === 'CLAIM_FENCED') return 'fenced';
  if (code === 'CLAIM_CONFLICT') return 'claim_conflict';
  return 'failed';
}

/** Returns true if `--json` already appears as a flag (not as the value of a preceding option) in `args`. */
function hasJsonFlag(args) {
  for (let i = 1; i < args.length; i += 1) {
    const token = args[i];
    if (token === '--json') return true;
    if (TICKET_VALUE_FLAGS.has(token)) {
      i += 1;
    }
  }
  return false;
}

/**
 * Validates and extracts lease metadata from `ticket.sh {claim,handoff,renew,release,verify} --json`.
 * Fails closed on empty/non-JSON/non-object output, mismatched `action`, missing `status`, invalid `issue`/`actor`/`lease_epoch`,
 * missing or invalid `expires_at`, or missing `from_actor`/`to_actor` on `handoff`.
 */
export function parseTicketJsonOutput(subcommand, stdout) {
  const trimmed = typeof stdout === 'string' ? stdout.trim() : '';
  if (!trimmed) {
    return { ok: false, error: `ticket.sh ${subcommand} --json returned empty stdout (fail-closed)` };
  }
  let parsed;
  try {
    parsed = JSON.parse(trimmed);
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    return { ok: false, error: `ticket.sh ${subcommand} --json returned invalid JSON: ${detail} (fail-closed)` };
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    return { ok: false, error: `ticket.sh ${subcommand} --json returned non-object JSON (fail-closed)` };
  }

  if (parsed.action !== subcommand) {
    return {
      ok: false,
      error: `ticket.sh ${subcommand} --json action mismatch: expected '${subcommand}', got '${String(parsed.action)}' (fail-closed)`,
    };
  }
  if (typeof parsed.status !== 'string' || parsed.status.trim().length === 0) {
    return { ok: false, error: `ticket.sh ${subcommand} --json missing valid 'status' (fail-closed)` };
  }
  if (typeof parsed.issue !== 'number' || !Number.isSafeInteger(parsed.issue) || parsed.issue <= 0) {
    return { ok: false, error: `ticket.sh ${subcommand} --json missing valid 'issue' (fail-closed)` };
  }
  if (typeof parsed.actor !== 'string' || parsed.actor.trim().length === 0) {
    return { ok: false, error: `ticket.sh ${subcommand} --json missing valid 'actor' (fail-closed)` };
  }
  if (
    typeof parsed.lease_epoch !== 'number' ||
    !Number.isSafeInteger(parsed.lease_epoch) ||
    parsed.lease_epoch <= 0
  ) {
    return { ok: false, error: `ticket.sh ${subcommand} --json missing valid 'lease_epoch' (fail-closed)` };
  }
  if (
    !('expires_at' in parsed) ||
    (parsed.expires_at !== null &&
      (typeof parsed.expires_at !== 'string' || parsed.expires_at.trim().length === 0))
  ) {
    return { ok: false, error: `ticket.sh ${subcommand} --json missing valid 'expires_at' (fail-closed)` };
  }
  if (subcommand === 'handoff') {
    if (typeof parsed.from_actor !== 'string' || parsed.from_actor.trim().length === 0) {
      return { ok: false, error: "ticket.sh handoff --json missing valid 'from_actor' (fail-closed)" };
    }
    if (typeof parsed.to_actor !== 'string' || parsed.to_actor.trim().length === 0) {
      return { ok: false, error: "ticket.sh handoff --json missing valid 'to_actor' (fail-closed)" };
    }
  }

  return {
    ok: true,
    epoch: parsed.lease_epoch,
    expiresAt: parsed.expires_at,
    data: parsed,
  };
}

/** Runs `ticket.sh`, automatically appending `--json` on lease subcommands and failing closed on malformed JSON. */
export async function runTicketCli(runtime, args, cwd) {
  const subcommand = args[0];
  const expectsJson = JSON_TICKET_SUBCOMMANDS.has(subcommand);
  const fullArgs = expectsJson && !hasJsonFlag(args) ? [...args, '--json'] : args;

  const cmdOptions = {
    cwd,
    env: runtime.env,
    timeoutMs: DEFAULT_CMD_TIMEOUT_MS,
    maxOutputBytes: MAX_HELPER_OUTPUT_BYTES,
    detached: true,
    logErr: logTrackerErr,
  };

  // Run executable directly so both bash scripts and wrapper stubs execute cleanly.
  const isExec = isExecutableFile(runtime.ticketScriptPath, logTrackerErr);
  const res = isExec
    ? await runBoundedCommand(runtime.ticketScriptPath, fullArgs, cmdOptions)
    : await runBoundedCommand('bash', [runtime.ticketScriptPath, ...fullArgs], cmdOptions);

  const stdout = res.stdout.trim();
  const stderr = res.stderr.trim();

  if (res.error) {
    return {
      ok: false,
      code: 'CLAIM_ERROR',
      exitCode: res.code,
      stdout,
      stderr: res.error,
    };
  }
  if (res.code === 0) {
    if (expectsJson) {
      const parsed = parseTicketJsonOutput(subcommand, stdout);
      if (!parsed.ok) {
        return {
          ok: false,
          code: 'CLAIM_ERROR',
          exitCode: 0,
          stdout,
          stderr: parsed.error,
        };
      }
      return {
        ok: true,
        exitCode: 0,
        epoch: parsed.epoch,
        expiresAt: parsed.expiresAt,
        data: parsed.data,
        stdout,
        stderr,
      };
    }
    return {
      ok: true,
      exitCode: 0,
      stdout,
      stderr,
    };
  }
  return {
    ok: false,
    code: mapTicketExitCode(res.code),
    exitCode: res.code,
    stdout,
    stderr,
  };
}

/**
 * Surveys open dispatchable GitHub issues via `ticket.sh survey` and enriches missing bodies/blockers via `gh`.
 * Honors `options.skipIssues` to avoid re-fetching already-attempted issues, fetches body & blockers concurrently
 * per issue, and fails closed on any failed `gh` read (`RULE-018`).
 */
export async function surveyGitHubTickets(runtime, cwd, options) {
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

  let parsed;
  try {
    parsed = JSON.parse(surveyOutcome.stdout);
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    throw new SubagentError('CLAIM_ERROR', `ticket.sh survey returned invalid JSON: ${detail}`, {
      cause: error,
    });
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new SubagentError('CLAIM_ERROR', 'ticket.sh survey returned non-object JSON');
  }

  const rawIssues = Array.isArray(parsed.issues) ? parsed.issues : [];
  const skipIssues = options.skipIssues;
  const repoApi = options.repo ?? '{owner}/{repo}';
  const ghOpts = {
    cwd,
    env: runtime.env,
    timeoutMs: DEFAULT_CMD_TIMEOUT_MS,
    maxOutputBytes: MAX_HELPER_OUTPUT_BYTES,
    detached: true,
    logErr: logTrackerErr,
  };

  const eligibleItems = [];
  for (const item of rawIssues) {
    if (!item || typeof item !== 'object' || Array.isArray(item)) continue;
    const num = typeof item.number === 'number' ? item.number : typeof item.issue === 'number' ? item.issue : NaN;
    if (!Number.isSafeInteger(num) || num <= 0) continue;
    if (skipIssues && skipIssues.has(num)) continue;

    // Match tools/ticket/ownership.py:cmd_survey schema (blocked, ready-for-human, active vs expired claim).
    const labels = Array.isArray(item.labels)
      ? item.labels.filter((l) => typeof l === 'string')
      : [];
    if (item.blocked === true || labels.includes('ready-for-human')) {
      continue;
    }
    const rawClaim = item.claim;
    if (rawClaim && typeof rawClaim === 'object' && !Array.isArray(rawClaim)) {
      if (rawClaim.expired !== true) {
        continue;
      }
    }
    eligibleItems.push({ item, num });
  }

  return Promise.all(
    eligibleItems.map(async ({ item, num }) => {
      const title = typeof item.title === 'string' ? item.title : `ticket-${num}`;

      const fetchBody = async () => {
        if (typeof item.body === 'string' && item.body.length > 0) {
          return item.body;
        }
        const ghArgs = ['issue', 'view', String(num), '--json', 'body,title'];
        if (options.repo) ghArgs.push('-R', options.repo);
        const ghRes = await runBoundedCommand('gh', ghArgs, ghOpts);
        if (ghRes.code !== 0 || ghRes.error) {
          throw new SubagentError(
            'CLAIM_ERROR',
            `gh issue view #${num} failed (RULE-018 stop on failed reads): ${ghRes.stderr.trim() || ghRes.error || `exit ${ghRes.code}`}`,
          );
        }
        try {
          const detail = JSON.parse(ghRes.stdout.trim());
          return typeof detail.body === 'string' ? detail.body : '';
        } catch (error) {
          const detail = error instanceof Error ? error.message : String(error);
          throw new SubagentError('CLAIM_ERROR', `gh issue view #${num} returned invalid JSON: ${detail}`, {
            cause: error,
          });
        }
      };

      const fetchBlockers = async () => {
        if (Array.isArray(item.blockers)) {
          return item.blockers.filter((b) => typeof b === 'number' && Number.isSafeInteger(b) && b > 0);
        }
        const depRes = await runBoundedCommand(
          'gh',
          ['api', `repos/${repoApi}/issues/${num}/dependencies/blocked_by`],
          ghOpts,
        );
        if (depRes.code !== 0 || depRes.error) {
          throw new SubagentError(
            'CLAIM_ERROR',
            `gh api blocked_by for #${num} failed (RULE-018 stop on failed reads): ${depRes.stderr.trim() || depRes.error || `exit ${depRes.code}`}`,
          );
        }
        try {
          const deps = JSON.parse(depRes.stdout.trim() || '[]');
          const out = [];
          if (Array.isArray(deps)) {
            for (const dep of deps) {
              if (dep && typeof dep === 'object' && !Array.isArray(dep)) {
                if (dep.state === 'open' && typeof dep.number === 'number' && Number.isSafeInteger(dep.number)) {
                  out.push(dep.number);
                }
              }
            }
          }
          return out;
        } catch (error) {
          const detail = error instanceof Error ? error.message : String(error);
          throw new SubagentError('CLAIM_ERROR', `gh api blocked_by for #${num} returned invalid JSON: ${detail}`, {
            cause: error,
          });
        }
      };

      const [body, blockers] = await Promise.all([fetchBody(), fetchBlockers()]);
      const ownedFiles = parseOwnedFilesFromIssueBody(body, logTrackerErr);
      const slug = sanitizeSlug(
        title.slice(0, MAX_TITLE_SLUG_CHARS).replace(/[^a-zA-Z0-9]+/g, '-').replace(/^-+|-+$/g, '') ||
          `ticket-${num}`,
      );
      const tierMatch = /\bTier:\s*(Small|Standard|Operational|Research)\b/i.exec(body);
      const tier = tierMatch ? tierMatch[1] : 'Standard';

      return {
        issue: num,
        slug,
        tier,
        ownedFiles,
        blockers,
        title,
        body,
      };
    }),
  );
}
