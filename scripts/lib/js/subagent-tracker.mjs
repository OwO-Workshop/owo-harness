// Ticket CLI (--json contract) and GitHub survey adapter for .pi/extensions/owo-subagent.ts.
// Parses structured JSON from ticket.sh claim|handoff|renew|verify|release --json directly
// and fails closed on malformed or incomplete responses without prose regex scraping.

import { isExecutableFile, runBoundedCommand } from './runtime-helpers.mjs';
import {
  DEFAULT_CMD_TIMEOUT_MS,
  MAX_HELPER_OUTPUT_BYTES,
  SubagentError,
  parseOwnedFilesFromIssueBody,
  sanitizeSlug,
} from './subagent-core.mjs';

export const JSON_TICKET_SUBCOMMANDS = new Set(['claim', 'handoff', 'renew', 'release', 'verify']);

function logTrackerErr(context, error) {
  const detail = error instanceof Error ? error.message : String(error);
  process.stderr.write(`owo-subagent: ${context}: ${detail}\n`);
}

export function mapTicketExitCode(code) {
  if (code === 3) return 'CLAIM_CONFLICT';
  if (code === 5) return 'CLAIM_FENCED';
  return 'CLAIM_ERROR';
}

export function claimStatusFromCode(code) {
  if (code === 'CLAIM_FENCED') return 'fenced';
  if (code === 'CLAIM_CONFLICT') return 'claim_conflict';
  return 'failed';
}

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

  if (typeof parsed.issue !== 'number' || !Number.isSafeInteger(parsed.issue) || parsed.issue <= 0) {
    return { ok: false, error: `ticket.sh ${subcommand} --json missing valid 'issue' (fail-closed)` };
  }

  const allowNullLease =
    (subcommand === 'verify' && parsed.status === 'closed_unclaimed') ||
    (subcommand === 'release' && parsed.status === 'noop');

  if (allowNullLease) {
    return {
      ok: true,
      epoch: parsed.lease_epoch ?? undefined,
      expiresAt: parsed.expires_at ?? null,
      data: parsed,
    };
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

  return {
    ok: true,
    epoch: parsed.lease_epoch,
    expiresAt: parsed.expires_at,
    data: parsed,
  };
}

export async function runTicketCli(runtime, args, cwd) {
  const subcommand = args[0];
  const expectsJson = JSON_TICKET_SUBCOMMANDS.has(subcommand);
  const fullArgs = expectsJson && !args.includes('--json') ? [...args, '--json'] : args;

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
    throw new SubagentError('CLAIM_ERROR', `ticket.sh survey returned invalid JSON: ${detail}`);
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new SubagentError('CLAIM_ERROR', 'ticket.sh survey returned non-object JSON');
  }

  const rawIssues = Array.isArray(parsed.issues) ? parsed.issues : [];
  const candidates = [];
  const repoApi = options.repo ?? '{owner}/{repo}';
  const ghOpts = {
    cwd,
    env: runtime.env,
    timeoutMs: DEFAULT_CMD_TIMEOUT_MS,
    maxOutputBytes: MAX_HELPER_OUTPUT_BYTES,
    detached: true,
    logErr: logTrackerErr,
  };

  for (const item of rawIssues) {
    if (!item || typeof item !== 'object' || Array.isArray(item)) continue;
    const num = typeof item.number === 'number' ? item.number : typeof item.issue === 'number' ? item.issue : NaN;
    if (!Number.isSafeInteger(num) || num <= 0) continue;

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

    const title = typeof item.title === 'string' ? item.title : `ticket-${num}`;
    let body = typeof item.body === 'string' ? item.body : '';
    if (!body) {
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
        body = typeof detail.body === 'string' ? detail.body : '';
      } catch (error) {
        const detail = error instanceof Error ? error.message : String(error);
        throw new SubagentError('CLAIM_ERROR', `gh issue view #${num} returned invalid JSON: ${detail}`);
      }
    }

    let blockers = [];
    if (Array.isArray(item.blockers)) {
      blockers = item.blockers.filter((b) => typeof b === 'number' && Number.isSafeInteger(b) && b > 0);
    } else {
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
        if (Array.isArray(deps)) {
          for (const dep of deps) {
            if (dep && typeof dep === 'object' && !Array.isArray(dep)) {
              if (dep.state === 'open' && typeof dep.number === 'number' && Number.isSafeInteger(dep.number)) {
                blockers.push(dep.number);
              }
            }
          }
        }
      } catch (error) {
        const detail = error instanceof Error ? error.message : String(error);
        throw new SubagentError('CLAIM_ERROR', `gh api blocked_by for #${num} returned invalid JSON: ${detail}`);
      }
    }

    const ownedFiles = parseOwnedFilesFromIssueBody(body, logTrackerErr);
    const slug = sanitizeSlug(
      title.slice(0, 48).replace(/[^a-zA-Z0-9]+/g, '-').replace(/^-+|-+$/g, '') || `ticket-${num}`,
    );
    const tierMatch = /\bTier:\s*(Small|Standard|Operational|Research)\b/i.exec(body);
    const tier = tierMatch ? tierMatch[1] : 'Standard';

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
