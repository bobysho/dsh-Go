// ChatGPT account pool: account registry (import, token refresh, quota), the
// pool router, and the real loopback gateway routing over a mock ChatGPT
// Codex backend (per-account headers, failover, cooldown, affinity, 401
// refresh, quota from response headers), plus the hub/bridge commands.
//   node --test runtime/tests/agent-host-codex-pool.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { CodexAccounts, quotaFromHeaders, quotaFromUsage, usedPercentOf } from '../agent-host/lib/agents/codex-accounts.js';
import { CodexPoolRouter, poolOf } from '../agent-host/lib/agents/codex-pool.js';
import { chatGptCodexBody, createChannelGateway, finalResponseFromSse } from '../agent-host/lib/agents/gateway.js';
import { createAgentCommands, runAgentCommand } from '../agent-host/lib/agents/commands.js';
import { AgentHub } from '../agent-host/lib/agents/hub.js';

const vendor = await import('../agent-host/lib/vendor/agent-backends/agent-backends.mjs');

const AUTH = 'https://api.openai.com/auth';
const HOUR = 3600;

/** An unsigned JWT with the claims this code reads (exp, email, ChatGPT plan/account/user). */
function jwt({ exp = Math.floor(Date.now() / 1000) + 10 * HOUR, email, plan = 'plus', account, user, tag = '' } = {}) {
  const enc = value => Buffer.from(JSON.stringify(value)).toString('base64url');
  return `${enc({ alg: 'none' })}.${enc({ exp, email, [AUTH]: { chatgpt_plan_type: plan, chatgpt_account_id: account, chatgpt_user_id: user }, tag })}.sig`;
}

/** One exported account in the CLIProxyAPI / cockpit shape. */
function exported(n, { exp, plan = 'plus' } = {}) {
  const account = `0000000${n}-aaaa-bbbb-cccc-00000000000${n}`;
  const email = `user${n}@example.com`;
  return {
    email,
    account_id: account,
    access_token: jwt({ exp, email, plan, account, user: `user-${n}`, tag: `access-${n}` }),
    refresh_token: `rt-${n}-0`,
    id_token: jwt({ exp, email, plan, account, user: `user-${n}` }),
    type: 'codex',
  };
}

/** In-memory stand-in for the DSH credential store. */
function memoryModule() {
  const refs = new Map();
  return {
    refs,
    channelTokenRef: id => `CHANNEL_${id.toUpperCase().replace(/[^A-Z0-9]+/g, '_')}_TOKEN`,
    fileChannelTokens: () => ({
      read: ref => refs.get(ref),
      write: (ref, value) => { refs.set(ref, value); },
      erase: ref => { refs.delete(ref); },
    }),
  };
}

function startServer(handler) {
  const srv = createServer((req, res) => void handler(req, res));
  return new Promise((resolve, reject) => {
    srv.once('error', reject).listen(0, '127.0.0.1', () => {
      resolve({
        url: `http://127.0.0.1:${srv.address().port}`,
        close: () => new Promise(r => { srv.close(() => r()); srv.closeAllConnections?.(); }),
      });
    });
  });
}

async function bodyOf(req) {
  let raw = '';
  for await (const chunk of req) raw += chunk;
  return raw ? JSON.parse(raw) : null;
}

/**
 * Mock ChatGPT backend: /codex/responses (SSE), /wham/usage and /oauth/token.
 * `plan` decides per account id what the next responses call returns.
 */
async function mockChatGpt(t) {
  const calls = { responses: [], token: [], usage: [], models: [] };
  const plan = new Map(); // chatgpt-account-id -> array of statuses to return next (default 200)
  const used = new Map(); // chatgpt-account-id -> primary used percent reported in response headers (default 40)
  let rotation = 0;
  const server = await startServer(async (req, res) => {
    const url = new URL(req.url, 'http://x');
    if (url.pathname === '/oauth/token') {
      const body = await bodyOf(req);
      calls.token.push(body);
      if (body.refresh_token === 'rt-spent') {
        res.writeHead(400, { 'content-type': 'application/json' }).end(JSON.stringify({ error: 'invalid_grant', error_description: 'refresh token reused' }));
        return;
      }
      rotation += 1;
      res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify({
        access_token: jwt({ email: 'r@example.com', account: 'x', user: 'u', tag: `rotated-${rotation}` }),
        refresh_token: `rt-rotated-${rotation}`,
      }));
      return;
    }
    if (url.pathname === '/wham/usage') {
      calls.usage.push(req.headers['chatgpt-account-id']);
      res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify({
        plan_type: 'free',
        rate_limit: { allowed: true, limit_reached: false, primary_window: { used_percent: 12, limit_window_seconds: 2592000, reset_after_seconds: 1000, reset_at: 1900000000 }, secondary_window: null },
      }));
      return;
    }
    if (url.pathname === '/codex/models') {
      const account = req.headers['chatgpt-account-id'];
      calls.models.push({ account, version: url.searchParams.get('client_version') });
      if (account === exported(3).account_id) {
        res.writeHead(500).end('boom');
        return;
      }
      // Account 1 (plus) sees one more model than account 2.
      const models = [
        { slug: 'gpt-6-luna', display_name: 'GPT-6-Luna', visibility: 'list', priority: 2, context_window: 272000 },
        { slug: 'gpt-reserve', display_name: 'GPT-Reserve', visibility: 'hide', priority: 1 },
        ...(account === exported(1).account_id ? [{ slug: 'gpt-6-sol', display_name: 'GPT-6-Sol', visibility: 'list', priority: 3 }] : []),
      ];
      res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify({ models }));
      return;
    }
    if (url.pathname === '/codex/responses') {
      const body = await bodyOf(req);
      const account = req.headers['chatgpt-account-id'];
      calls.responses.push({ account, auth: req.headers.authorization, originator: req.headers.originator, model: body.model, session: req.headers.session_id, body });
      // The real backend's rules (measured): list input, stream on, store off, no sampling knobs.
      const broken = !Array.isArray(body.input) ? 'Input must be a list'
        : body.stream !== true ? 'Stream must be set to true'
          : body.store !== false ? 'Store must be set to false'
            : ['temperature', 'top_p', 'metadata', 'previous_response_id', 'truncation', 'user'].find(k => k in body);
      if (broken) {
        res.writeHead(400, { 'content-type': 'application/json' }).end(JSON.stringify({ detail: String(broken) }));
        return;
      }
      const queue = plan.get(account) ?? [];
      const status = queue.length ? queue.shift() : 200;
      if (status !== 200) {
        res.writeHead(status, { 'content-type': 'application/json', 'retry-after': '60' })
          .end(JSON.stringify({ error: { type: status === 429 ? 'usage_limit_reached' : 'invalid_token', message: `status ${status}` } }));
        return;
      }
      res.writeHead(200, {
        'content-type': 'text/event-stream',
        'x-codex-primary-used-percent': String(used.get(account) ?? 40),
        'x-codex-primary-window-minutes': '300',
        'x-codex-primary-reset-after-seconds': '600',
        'x-codex-secondary-used-percent': '10',
        'x-codex-secondary-window-minutes': '10080',
        'x-codex-secondary-reset-after-seconds': '6000',
        'x-codex-plan-type': 'plus',
      });
      res.write(`event: response.output_text.delta\ndata: ${JSON.stringify({ type: 'response.output_text.delta', delta: `hi from ${account}` })}\n\n`);
      res.end(`event: response.completed\ndata: ${JSON.stringify({ type: 'response.completed', response: { id: 'r1', status: 'completed' } })}\n\n`);
      return;
    }
    res.writeHead(404).end();
  });
  t.after(() => server.close());
  return { server, calls, plan, used };
}

/**
 * A gateway with one pool channel reachable the way the DSH engine calls it: /gw/pool-<id>/v1 with the
 * pool key (no loopback token), as the hub wires it (resolveRoute by slug + authorize).
 */
async function directPoolGateway(t, mock, accounts, { preferredPort } = {}) {
  const router = new CodexPoolRouter({ accounts, upstreamBase: `${mock.server.url}/codex` });
  const channel = { id: 'gpt', name: 'GPT Pool', endpoints: { responses: 'unused' }, models: ['gpt-5.6-luna'], transport: 'gateway', authHeader: 'auto', headers: {}, modelSlots: {}, pool: poolOf({ strategy: 'auto' }) };
  const gateway = createChannelGateway({
    resolveRoute: async (slug, context) => (slug === 'pool-gpt' ? router.expand({ backendId: 'pool:gpt', channel, token: 'dsh-pool-key', fallbacks: [] }, context) : null),
    observe: event => router.observe(event),
    authorize: (slug, token) => slug === 'pool-gpt' && token === 'dsh-pool-key',
    preferredPort,
  });
  const started = await gateway.ensureStarted();
  t.after(() => gateway.close());
  const url = `http://127.0.0.1:${started.port}/gw/pool-gpt/v1`;
  const ask = (body, key = 'dsh-pool-key') => fetch(`${url}/responses`, {
    method: 'POST',
    headers: { authorization: `Bearer ${key}`, 'content-type': 'application/json' },
    body: JSON.stringify(body),
  });
  return { ask, url, port: started.port, gateway };
}

function accountsWith(t, mock, extra = {}) {
  const dataRoot = mkdtempSync(join(tmpdir(), 'codex-pool-'));
  t.after(() => rmSync(dataRoot, { recursive: true, force: true }));
  const module = memoryModule();
  const accounts = new CodexAccounts({
    module, dataRoot,
    urls: mock ? { token: `${mock.server.url}/oauth/token`, usage: `${mock.server.url}/wham/usage`, models: `${mock.server.url}/codex/models` } : {},
    ...extra,
  });
  return { accounts, module, dataRoot };
}

/** A gateway whose only route is a pool channel for Codex, routed by a real CodexPoolRouter. */
async function poolGateway(t, mock, accounts, pool) {
  const router = new CodexPoolRouter({ accounts, upstreamBase: `${mock.server.url}/codex` });
  const channel = { id: 'gpt-pool', name: 'GPT Pool', endpoints: { responses: 'unused' }, models: ['gpt-5.6-luna'], transport: 'gateway', authHeader: 'auto', headers: {}, modelSlots: {}, pool: poolOf(pool) };
  const gateway = createChannelGateway({
    resolveRoute: async (slug, context) => router.expand({ backendId: 'codex', channel, token: 'dsh-pool-key', fallbacks: [] }, context),
    observe: event => router.observe(event),
  });
  const { port, token } = await gateway.ensureStarted();
  t.after(() => gateway.close());
  const ask = (extraHeaders = {}) => fetch(`http://127.0.0.1:${port}/gw/codex/v1/responses`, {
    method: 'POST',
    headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json', ...extraHeaders },
    body: JSON.stringify({ model: 'gpt-5.6-luna', input: 'hi', stream: true, store: false }),
  });
  return { ask, gateway, router, port, token };
}

const accountIdsOf = accounts => accounts.list().accounts.map(a => a.id);

// ---------------------------------------------------------------------------
// Registry
// ---------------------------------------------------------------------------

test('import takes CLIProxy exports and Codex auth.json, keeps tokens out of every view, and never rolls tokens back', t => {
  const { accounts, module } = accountsWith(t);
  const authJson = { tokens: { ...exported(3), account_id: exported(3).account_id }, OPENAI_API_KEY: null };
  const first = accounts.import(JSON.stringify([exported(1), exported(2)]));
  assert.equal(first.added, 2);
  const second = accounts.import(authJson);
  assert.equal(second.added, 1);
  const view = accounts.list();
  assert.equal(view.accounts.length, 3);
  assert.deepEqual(view.accounts.map(a => a.email), ['user1@example.com', 'user2@example.com', 'user3@example.com']);
  assert.ok(view.accounts.every(a => /^acct-[a-f0-9]{10}$/.test(a.id) && a.planType === 'plus'));
  const text = JSON.stringify(view);
  assert.doesNotMatch(text, /rt-1-0|access-1|eyJ/);
  assert.equal(module.refs.size, 3);

  // An older export of the same account must not replace newer stored tokens.
  const older = { ...exported(1, { exp: Math.floor(Date.now() / 1000) + HOUR }), refresh_token: 'rt-old' };
  const again = accounts.import([older]);
  assert.equal(again.updated, 1);
  const stored = [...module.refs.values()].map(v => JSON.parse(v).r);
  assert.ok(stored.includes('rt-1-0') && !stored.includes('rt-old'));

  assert.throws(() => accounts.import('not json'), { code: 'bad-request' });
  assert.throws(() => accounts.import([{ email: 'x' }]), { code: 'bad-request' });
});

test('concurrent requests on an expiring token refresh it once and store the rotated refresh token', async t => {
  const mock = await mockChatGpt(t);
  const { accounts, module } = accountsWith(t, mock);
  accounts.import([exported(1, { exp: Math.floor(Date.now() / 1000) + 60 })]);
  const [id] = accountIdsOf(accounts);
  const results = await Promise.all([accounts.freshTokens(id), accounts.freshTokens(id), accounts.freshTokens(id)]);
  assert.equal(mock.calls.token.length, 1);
  assert.equal(mock.calls.token[0].grant_type, 'refresh_token');
  assert.equal(mock.calls.token[0].refresh_token, 'rt-1-0');
  assert.ok(results.every(r => r.access === results[0].access));
  assert.equal(JSON.parse([...module.refs.values()][0]).r, 'rt-rotated-1');
  // A fresh token is used as is.
  await accounts.freshTokens(id);
  assert.equal(mock.calls.token.length, 1);
});

test('a spent refresh token marks the account for sign-in; quota comes from wham/usage', async t => {
  const mock = await mockChatGpt(t);
  const { accounts } = accountsWith(t, mock);
  accounts.import([{ ...exported(1, { exp: Math.floor(Date.now() / 1000) - 10 }), refresh_token: 'rt-spent' }, exported(2, { plan: 'free' })]);
  const [spent, good] = accountIdsOf(accounts);
  await assert.rejects(accounts.freshTokens(spent), { code: 'account-reauth-required' });
  const view = accounts.list().accounts.find(a => a.id === spent);
  assert.equal(view.requiresReauth, true);
  assert.equal(view.reauthReason, 'refresh-token-reused');

  const { account } = await accounts.refreshQuota(good);
  assert.equal(account.planType, 'free');
  assert.equal(account.usedPercent, 12);
  assert.deepEqual(account.quota.windows.map(w => [w.kind, w.usedPercent, w.windowMinutes]), [['primary', 12, 43200]]);
});

test('quota parsing: usage body, x-codex headers, expired windows count as reset', () => {
  const now = 1_000_000_000_000;
  const q = quotaFromUsage({ plan_type: 'plus', rate_limit: { limit_reached: false, primary_window: { used_percent: 65, limit_window_seconds: 18000, reset_after_seconds: 100 }, secondary_window: { used_percent: 69, limit_window_seconds: 604800, reset_at: 2000 } } }, now);
  assert.equal(q.planType, 'plus');
  assert.equal(usedPercentOf(q, now), 65); // the weekly window reset long ago (reset_at 2000 s)
  const h = quotaFromHeaders(new Headers({ 'x-codex-primary-used-percent': '100', 'x-codex-primary-window-minutes': '43200', 'x-codex-primary-reset-after-seconds': '50', 'x-codex-secondary-used-percent': '0', 'x-codex-secondary-window-minutes': '0' }), now);
  assert.deepEqual(h.windows.map(w => [w.kind, w.usedPercent]), [['primary', 100]]);
  assert.equal(usedPercentOf(h, now), 100);
  assert.equal(usedPercentOf(h, now + 60_000), 0);
  assert.equal(quotaFromHeaders(new Headers({}), now), undefined);
});

test('the upstream model catalog is merged per model across the pool, failing accounts reported', async t => {
  const mock = await mockChatGpt(t);
  const { accounts } = accountsWith(t, mock);
  accounts.import([exported(1), exported(2), exported(3)]);
  const [a1, a2, a3] = accountIdsOf(accounts);
  const all = await accounts.models();
  assert.equal(all.asked, 3);
  assert.deepEqual(all.models, [
    { id: 'gpt-reserve', name: 'GPT-Reserve', listed: false, accounts: 2 },
    { id: 'gpt-6-luna', name: 'GPT-6-Luna', listed: true, contextWindow: 272000, accounts: 2 },
    { id: 'gpt-6-sol', name: 'GPT-6-Sol', listed: true, accounts: 1 },
  ]);
  assert.deepEqual(all.failed.map(f => f.accountId), [a3]);
  assert.match(all.failed[0].error, /HTTP 500/);
  // The catalog is asked as a recent Codex client: older clients see fewer models.
  assert.ok(mock.calls.models.every(c => /^\d+\.\d+\.\d+$/.test(c.version) && c.version !== '0.1.0'));
  const two = await accounts.models([a2]);
  assert.deepEqual(two.models.map(m => [m.id, m.accounts]), [['gpt-reserve', 1], ['gpt-6-luna', 1]]);
  assert.equal(two.failed.length, 0);
  accounts.update(a1, { disabled: true });
  assert.equal((await accounts.models()).asked, 2); // a disabled account is not asked unless named
});

test('ChatGPT Codex body rules and folding a Responses stream', () => {
  const out = chatGptCodexBody({ model: 'm', input: 'hi', stream: false, store: true, temperature: 0.2, top_p: 1, metadata: {}, user: 'u', truncation: 'auto', previous_response_id: 'r', service_tier: 'auto', max_output_tokens: 9, prompt_cache_key: 'k' });
  assert.deepEqual(out, { model: 'm', input: [{ role: 'user', content: 'hi' }], stream: true, store: false, max_output_tokens: 9, prompt_cache_key: 'k' });
  assert.equal(chatGptCodexBody({ input: [], service_tier: 'priority' }).service_tier, 'priority');
  const sse = 'event: response.created\ndata: {"type":"response.created","response":{"id":"r","status":"in_progress"}}\n\n'
    + 'event: response.completed\ndata: {"type":"response.completed","response":{"id":"r","status":"completed","output":[]}}\n\n';
  assert.deepEqual(finalResponseFromSse(sse), { id: 'r', status: 'completed', output: [] });
  assert.equal(finalResponseFromSse('event: x\ndata: {}\n\n'), null);
});

test('the DSH engine reaches a pool with its pool key: body fixed for the backend, non-streaming folded, conversation kept', async t => {
  const mock = await mockChatGpt(t);
  const { accounts } = accountsWith(t, mock);
  accounts.import([exported(1), exported(2)]);
  const { ask } = await directPoolGateway(t, mock, accounts);
  assert.equal((await ask({ model: 'gpt-5.6-luna', input: [] }, 'wrong-key')).status, 401);
  assert.equal(mock.calls.responses.length, 0);

  // What the DSH engine sends (captured from dsh 0.3.0-rc.3): streamed, unstored, system message in input, cache key = session.
  const dshBody = { model: 'gpt-5.6-luna', stream: true, store: false, prompt_cache_key: 'session-A', max_output_tokens: 4096, input: [{ role: 'system', content: 'be brief' }, { role: 'user', content: 'hi' }] };
  const streamed = await ask(dshBody);
  assert.equal(streamed.status, 200);
  assert.match(await streamed.text(), /hi from/);
  const first = mock.calls.responses.at(-1).account;

  // Another client: non-streaming, a temperature, a string input. Fixed for the backend, the stream folded into JSON.
  const plain = await ask({ model: 'gpt-5.6-luna', input: 'hi', stream: false, temperature: 0.3, prompt_cache_key: 'session-A' });
  assert.equal(plain.status, 200);
  assert.match(plain.headers.get('content-type'), /application\/json/);
  const json = await plain.json();
  assert.equal(json.status, 'completed');
  const sent = mock.calls.responses.at(-1).body;
  assert.deepEqual([sent.stream, sent.store, 'temperature' in sent, Array.isArray(sent.input)], [true, false, false, true]);
  // Same prompt_cache_key, same account (affinity from the body, not a header).
  assert.equal(mock.calls.responses.at(-1).account, first);
});

test('the gateway takes its preferred port, and any free port when that one is busy', async t => {
  const mock = await mockChatGpt(t);
  const { accounts } = accountsWith(t, mock);
  accounts.import([exported(1)]);
  const probe = createServer();
  await new Promise(r => probe.listen(0, '127.0.0.1', r));
  const busy = probe.address().port;
  const first = await directPoolGateway(t, mock, accounts, { preferredPort: busy });
  assert.notEqual(first.port, busy);
  await new Promise(r => probe.close(r));
  const second = await directPoolGateway(t, mock, accounts, { preferredPort: busy });
  assert.equal(second.port, busy);
  assert.equal((await second.ask({ model: 'gpt-5.6-luna', input: [{ role: 'user', content: 'x' }], stream: true, store: false })).status, 200);
});

test('pool settings are validated', () => {
  assert.deepEqual(poolOf({}), { accountIds: [], strategy: 'auto' });
  assert.deepEqual(poolOf({ strategy: 'round-robin', floorPercent: 5, affinity: false }), { accountIds: [], strategy: 'round-robin', floorPercent: 5, affinity: false });
  assert.throws(() => poolOf({ strategy: 'nope' }), { code: 'bad-request' });
  assert.throws(() => poolOf({ floorPercent: 80 }), { code: 'bad-request' });
  assert.throws(() => poolOf({ accountIds: ['x'] }), { code: 'bad-request' });
});

// ---------------------------------------------------------------------------
// Gateway routing over a mock ChatGPT backend
// ---------------------------------------------------------------------------

test('each request goes out on one account with its bearer token, account header and originator; quota is read back', async t => {
  const mock = await mockChatGpt(t);
  const { accounts } = accountsWith(t, mock);
  accounts.import([exported(1), exported(2)]);
  const { ask } = await poolGateway(t, mock, accounts, { strategy: 'ordered' });
  const res = await ask();
  assert.equal(res.status, 200);
  const text = await res.text();
  assert.match(text, /hi from 00000001/);
  const [call] = mock.calls.responses;
  assert.equal(call.account, exported(1).account_id);
  assert.equal(call.auth, `Bearer ${exported(1).access_token}`);
  assert.equal(call.originator, 'codex_cli_rs');
  assert.equal(call.model, 'gpt-5.6-luna');
  const view = accounts.list().accounts[0];
  assert.equal(view.usedPercent, 40);
  assert.deepEqual(view.quota.windows.map(w => w.kind), ['primary', 'secondary']);
});

test('a 429 fails over to the next account before the first byte, and the limited account cools down', async t => {
  const mock = await mockChatGpt(t);
  const { accounts } = accountsWith(t, mock);
  accounts.import([exported(1), exported(2)]);
  mock.plan.set(exported(1).account_id, [429]);
  const { ask } = await poolGateway(t, mock, accounts, { strategy: 'ordered' });
  const first = await ask();
  assert.equal(first.status, 200);
  assert.match(await first.text(), /hi from 00000002/);
  const second = await ask();
  assert.match(await second.text(), /hi from 00000002/);
  assert.deepEqual(mock.calls.responses.map(c => c.account.slice(0, 8)), ['00000001', '00000002', '00000002']);
});

test('auto prefers the account with more quota left; affinity keeps a conversation on its account', async t => {
  const mock = await mockChatGpt(t);
  const { accounts } = accountsWith(t, mock);
  accounts.import([exported(1), exported(2)]);
  const [a1, a2] = accountIdsOf(accounts);
  const soon = Date.now() + HOUR * 1000;
  accounts.noteQuota(a1, { limitReached: false, windows: [{ kind: 'primary', usedPercent: 90, resetAt: soon }], fetchedAt: Date.now() });
  accounts.noteQuota(a2, { limitReached: false, windows: [{ kind: 'primary', usedPercent: 10, resetAt: soon }], fetchedAt: Date.now() });
  // Account 2 answers with headers saying it is now 95% used, so auto would move away from it...
  mock.used.set(exported(2).account_id, 95);
  const { ask } = await poolGateway(t, mock, accounts, { strategy: 'auto' });
  await (await ask({ session_id: 'conv-A' })).text();
  assert.equal(mock.calls.responses.at(-1).account.slice(0, 8), '00000002');
  assert.equal(accounts.list().accounts.find(a => a.id === a2).usedPercent, 95);
  // ...but conversation A stays where its context lives, while a new conversation moves.
  await (await ask({ session_id: 'conv-A' })).text();
  assert.equal(mock.calls.responses.at(-1).account.slice(0, 8), '00000002');
  await (await ask({ session_id: 'conv-B' })).text();
  assert.equal(mock.calls.responses.at(-1).account.slice(0, 8), '00000001');
});

test('round-robin rotates; floorPercent skips nearly exhausted accounts; disabled accounts are skipped', async t => {
  const mock = await mockChatGpt(t);
  const { accounts } = accountsWith(t, mock);
  accounts.import([exported(1), exported(2), exported(3)]);
  const [a1, , a3] = accountIdsOf(accounts);
  accounts.update(a3, { disabled: true });
  const { ask } = await poolGateway(t, mock, accounts, { strategy: 'round-robin', floorPercent: 5 });
  for (let i = 0; i < 4; i += 1) await (await ask()).text();
  assert.deepEqual(mock.calls.responses.map(c => c.account.slice(0, 8)), ['00000001', '00000002', '00000001', '00000002']);
  accounts.noteQuota(a1, { limitReached: false, windows: [{ kind: 'primary', usedPercent: 97, resetAt: Date.now() + 1e6 }], fetchedAt: Date.now() });
  mock.calls.responses.length = 0;
  for (let i = 0; i < 2; i += 1) await (await ask()).text();
  assert.deepEqual(mock.calls.responses.map(c => c.account.slice(0, 8)), ['00000002', '00000002']);
});

test('a 401 makes the next use of that account refresh its token first', async t => {
  const mock = await mockChatGpt(t);
  const { accounts } = accountsWith(t, mock);
  accounts.import([exported(1)]);
  mock.plan.set(exported(1).account_id, [401]);
  const { ask, gateway } = await poolGateway(t, mock, accounts, { strategy: 'ordered' });
  const first = await ask();
  assert.equal(first.status, 401);
  const body = await first.text();
  assert.doesNotMatch(body, /eyJ|rt-1-0/);
  gateway.notifyRouteChange('codex'); // drop the gateway's auth cooldown, as a user retry after a while would
  const second = await ask();
  assert.equal(second.status, 200);
  await second.text();
  assert.equal(mock.calls.token.length, 1);
  assert.match(mock.calls.responses.at(-1).auth, /^Bearer /);
  assert.notEqual(mock.calls.responses.at(-1).auth, mock.calls.responses[0].auth);
});

test('a pool with no usable account answers 503 pool_empty; /models lists the pool models', async t => {
  const mock = await mockChatGpt(t);
  const { accounts } = accountsWith(t, mock);
  accounts.import([exported(1)]);
  const { ask, port, token } = await poolGateway(t, mock, accounts, {});
  const models = await fetch(`http://127.0.0.1:${port}/gw/codex/v1/models`, { headers: { authorization: `Bearer ${token}` } });
  assert.equal(models.status, 200);
  assert.deepEqual((await models.json()).data.map(m => m.id), ['gpt-5.6-luna']);
  accounts.update(accountIdsOf(accounts)[0], { disabled: true });
  const res = await ask();
  assert.equal(res.status, 503);
  assert.match(await res.text(), /pool_empty/);
});

// ---------------------------------------------------------------------------
// Hub + bridge commands
// ---------------------------------------------------------------------------

function hubFixture(t) {
  const root = mkdtempSync(join(tmpdir(), 'codex-pool-hub-'));
  const names = ['HOME', 'USERPROFILE', 'DSH_HOME', 'CODEX_HOME'];
  const saved = Object.fromEntries(names.map(name => [name, process.env[name]]));
  Object.assign(process.env, { HOME: join(root, 'home'), USERPROFILE: join(root, 'home'), DSH_HOME: join(root, 'dsh'), CODEX_HOME: join(root, 'codex') });
  const backend = id => ({ id, descriptor: { label: id }, async detect() { return { installed: true, auth: 'missing' }; } });
  const dataRoot = join(root, 'agents');
  const hub = new AgentHub({ dataRoot, load: async () => ({ ...vendor, claudeBackend: backend('claude'), codexBackend: backend('codex'), ACP_PRESETS: [] }) });
  const commands = createAgentCommands(hub);
  t.after(async () => {
    await hub.dispose();
    for (const [name, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
    rmSync(root, { recursive: true, force: true });
  });
  return { hub, dataRoot, run: message => runAgentCommand(commands, { id: 1, ...message }) };
}

test('bridge ops: import accounts, list them without tokens, save a pool channel and give it to Codex', async t => {
  const f = hubFixture(t);
  const imported = await f.run({ op: 'codex-account-import', data: JSON.stringify([exported(1), exported(2)]) });
  assert.equal(imported.ok, true, JSON.stringify(imported));
  assert.equal(imported.result.added, 2);
  const listed = await f.run({ op: 'codex-accounts' });
  assert.equal(listed.result.accounts.length, 2);
  assert.doesNotMatch(JSON.stringify([imported, listed]), /rt-1-0|eyJ/);
  const ids = listed.result.accounts.map(a => a.id);

  const saved = await f.run({ op: 'channel-save', name: 'GPT Pool', models: ['gpt-5.6-luna'], pool: { accountIds: ids, strategy: 'auto' } });
  assert.equal(saved.ok, true, JSON.stringify(saved));
  const channel = saved.result.channel;
  assert.equal(channel.transport, 'gateway');
  assert.deepEqual(channel.pool, { accountIds: ids, strategy: 'auto' });
  assert.equal(channel.endpoints.responses, 'https://chatgpt.com/backend-api/codex');
  assert.ok(channel.fits.includes('codex'));
  assert.equal(channel.keyTail.length, 4);

  const used = await f.run({ op: 'channel-use', channelId: channel.id, backend: 'codex', on: true });
  assert.equal(used.ok, true, JSON.stringify(used));
  assert.deepEqual(used.result.channel.uses, ['codex']);
  assert.equal(used.result.gateway.running, true);
  // Codex's own store points at the loopback gateway, never at a ChatGPT token or the pool key.
  const nativeFile = join(f.dataRoot, 'backends', 'codex', 'channels.json');
  const native = existsSync(nativeFile) ? readFileSync(nativeFile, 'utf8') : '';
  assert.match(native, /127\.0\.0\.1:\d+\/gw\/codex\/v1/);
  assert.doesNotMatch(native, /eyJ|rt-1-0|dsh-pool-/);

  // The DSH engine's way in: a loopback address on the pool's own path, called with the pool key.
  const keyed = await f.run({ op: 'channel-save', channelId: channel.id, name: 'GPT Pool', models: ['gpt-5.6-luna'], pool: { accountIds: ids, strategy: 'auto' }, key: 'dsh-pool-test-key' });
  assert.equal(keyed.ok, true, JSON.stringify(keyed));
  const endpoint = await f.run({ op: 'codex-pool-endpoint', channelId: channel.id });
  assert.equal(endpoint.ok, true, JSON.stringify(endpoint));
  assert.match(endpoint.result.baseUrl, new RegExp(`^http://127\\.0\\.0\\.1:\\d+/gw/pool-${channel.id}/v1$`));
  assert.doesNotMatch(JSON.stringify(endpoint), /dsh-pool-test-key/);
  const models = url => fetch(`${endpoint.result.baseUrl}/models`, { headers: { authorization: `Bearer ${url}` } });
  assert.equal((await models('nope')).status, 401);
  const poolModels = await models('dsh-pool-test-key');
  assert.equal(poolModels.status, 200);
  assert.deepEqual((await poolModels.json()).data.map(m => m.id), ['gpt-5.6-luna']);
  assert.equal((await f.run({ op: 'codex-pool-endpoint', channelId: 'not-a-pool' })).ok, false);

  const disabled = await f.run({ op: 'codex-account-update', accountId: ids[0], disabled: true, note: 'spare' });
  assert.equal(disabled.result.account.disabled, true);
  assert.equal(disabled.result.account.note, 'spare');
  const removed = await f.run({ op: 'codex-account-remove', accountId: ids[1] });
  assert.equal(removed.ok, true);
  assert.equal((await f.run({ op: 'codex-accounts' })).result.accounts.length, 1);
  const badId = await f.run({ op: 'codex-account-remove', accountId: 'nope' });
  assert.equal(badId.ok, false);
});
