// Tests for WebView owoLog helper: /api/logs/ingest forwarding, debug gating, ADR-0002 redaction, and standalone fallback.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const { createOwoLogger, redactLogFields } = require('../bridge.js');

test('owoLog forwards warn and error to POST /api/logs/ingest when OwOUI host is online', async () => {
  const calls = [];
  const consoleCalls = [];
  const host = {
    call: async (endpoint, body) => {
      calls.push({ endpoint, body });
      return { accepted: true, written: true };
    },
  };
  const logger = createOwoLogger({
    getHost: () => host,
    consoleImpl: {
      warn: (...args) => consoleCalls.push(['warn', ...args]),
      error: (...args) => consoleCalls.push(['error', ...args]),
      debug: (...args) => consoleCalls.push(['debug', ...args]),
    },
  });

  assert.equal(logger.debug('ui.debug_suppressed', { step: 1 }), false);
  assert.equal(calls.length, 0);

  assert.equal(logger.warn('bridge.poll_failed', { attempt: 2 }), true);
  assert.equal(logger.error('panel.render_failed', { error: 'boom' }, { requestId: 'req_1' }), true);
  assert.equal(calls.length, 2);
  assert.equal(calls[0].endpoint, '/api/logs/ingest');
  assert.deepEqual(calls[0].body, {
    service: 'harness',
    level: 'warn',
    target: 'harness::web',
    event: 'bridge.poll_failed',
    fields: { attempt: 2 },
  });
  assert.equal(calls[1].body.level, 'error');
  assert.equal(calls[1].body.request_id, 'req_1');
  assert.equal(consoleCalls.length, 0);
});

test('owoLog forwards debug to /api/logs/ingest only when debug is enabled', () => {
  const calls = [];
  const logger = createOwoLogger({
    getHost: () => ({ call: async (endpoint, body) => { calls.push({ endpoint, body }); } }),
    consoleImpl: { debug: () => {} },
    debugEnabled: false,
  });

  assert.equal(logger.debug('ui.trace_step', { pane: 'main' }), false);
  assert.equal(calls.length, 0);

  logger.setDebugEnabled(true);
  assert.equal(logger.debug('ui.trace_step', { pane: 'main' }), true);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].body.level, 'debug');
  assert.equal(calls[0].body.event, 'ui.trace_step');
});

test('owoLog falls back to console when standalone or when host ingest rejects', async () => {
  const standaloneLogs = [];
  const standalone = createOwoLogger({
    getHost: () => null,
    consoleImpl: {
      warn: (msg, fields) => standaloneLogs.push({ level: 'warn', msg, fields }),
      error: (msg, fields) => standaloneLogs.push({ level: 'error', msg, fields }),
    },
  });
  assert.equal(standalone.warn('bridge.offline', { retries: 1 }), false);
  assert.equal(standaloneLogs.length, 1);
  assert.equal(standaloneLogs[0].level, 'warn');
  assert.deepEqual(standaloneLogs[0].fields, { retries: 1 });

  const rejectedLogs = [];
  const failingHost = createOwoLogger({
    getHost: () => ({ call: () => Promise.reject(new Error('host down')) }),
    consoleImpl: {
      error: (msg, fields) => rejectedLogs.push({ level: 'error', msg, fields }),
    },
  });
  failingHost.error('panel.crash', { code: 500 });
  await new Promise((resolve) => setTimeout(resolve, 10));
  assert.equal(rejectedLogs.length, 1);
  assert.equal(rejectedLogs[0].level, 'error');
  assert.deepEqual(rejectedLogs[0].fields, { code: 500 });
});

test('redactLogFields enforces ADR-0002 redaction for sensitive keys, prefixes, and cyclic objects', () => {
  const fakeTok = 'gh' + 'p_1234567890abcdef';
  const cyclic = { label: 'loop', auth_hdr: 'bearer lower_tok' };
  cyclic.self = cyclic;
  const redacted = redactLogFields({
    safe_key: 'ok',
    token: 'plain-token',
    authorization: 'Bearer xyz',
    nested: { api_key: 'abc', note: fakeTok },
    cyclic,
  });
  assert.equal(redacted.safe_key, 'ok');
  assert.equal(redacted.token, '[REDACTED]');
  assert.equal(redacted.authorization, '[REDACTED]');
  assert.equal(redacted.nested.api_key, '[REDACTED]');
  assert.equal(redacted.nested.note, '[REDACTED]');
  assert.equal(redacted.cyclic.auth_hdr, '[REDACTED]');
  assert.equal(redacted.cyclic.self, '[TRUNCATED]');
});
