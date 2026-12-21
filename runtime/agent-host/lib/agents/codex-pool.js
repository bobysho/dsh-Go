// Account pool router: turns a model channel with a `pool` into one gateway
// candidate per ChatGPT account, ordered for this request.
//
// The gateway already knows how to try candidates in order, cool a failing
// one down and fail over before the first byte reaches the client. So the pool
// does not run requests itself: it only expands the route (resolveRoute) and
// learns from what came back (observe): quota from x-codex-* headers, a 401
// that calls for a token refresh, and which account a conversation sticks to.
import { CODEX_CHATGPT_BASE, CODEX_ORIGINATOR, quotaFromHeaders, usedPercentOf } from './codex-accounts.js';
import { AgentError } from './errors.js';

/**
 * Ordering of eligible accounts:
 * - auto: most quota left first, least recently used on ties (spreads load, drains nobody early)
 * - round-robin: rotate through accounts request by request
 * - ordered: the order of pool.accountIds (first is primary, the rest are backups)
 */
export const POOL_STRATEGIES = ['auto', 'round-robin', 'ordered'];
/** How many accounts one request may try; the gateway caps attempts the same way. */
const MAX_POOL_CANDIDATES = 3;
/** Conversations remembered for affinity (oldest forgotten first). */
const AFFINITY_LIMIT = 2000;
/** Request headers Codex sends that identify the conversation, in order of preference. */
const AFFINITY_HEADERS = ['session_id', 'conversation_id', 'x-session-id'];

const bad = message => new AgentError('bad-request', message);

/**
 * Validates the `pool` field of a channel:
 * { accountIds?: string[] (empty/absent = every enabled account), strategy?: POOL_STRATEGIES,
 *   floorPercent?: 0-50 (skip an account once less than this share of its quota is left),
 *   affinity?: boolean (default true: one conversation stays on one account) }
 */
export function poolOf(raw) {
  if (raw === undefined || raw === null) return undefined;
  if (typeof raw !== 'object' || Array.isArray(raw)) throw bad('pool is an object');
  const accountIds = raw.accountIds ?? [];
  if (!Array.isArray(accountIds) || accountIds.length > 500 || !accountIds.every(id => typeof id === 'string' && /^acct-[a-f0-9]{10}$/.test(id))) {
    throw bad('pool.accountIds is a list of account ids');
  }
  const strategy = raw.strategy ?? 'auto';
  if (!POOL_STRATEGIES.includes(strategy)) throw bad(`pool.strategy must be one of ${POOL_STRATEGIES.join(', ')}`);
  const floorPercent = raw.floorPercent ?? 0;
  if (!Number.isInteger(floorPercent) || floorPercent < 0 || floorPercent > 50) throw bad('pool.floorPercent is an integer from 0 to 50');
  if (raw.affinity !== undefined && typeof raw.affinity !== 'boolean') throw bad('pool.affinity is a boolean');
  return {
    accountIds: [...new Set(accountIds)],
    strategy,
    ...(floorPercent > 0 ? { floorPercent } : {}),
    ...(raw.affinity === false ? { affinity: false } : {}),
  };
}

/** Routes gateway requests of pool channels over the accounts of a CodexAccounts registry. */
export class CodexPoolRouter {
  #accounts;
  #now;
  /** `${channelId}::${conversation}` -> accountId of the last successful answer. */
  #affinity = new Map();
  /** channelId -> round-robin cursor. */
  #cursor = new Map();
  /** Upstream Responses base for every account (the ChatGPT Codex backend; tests point it at a mock). */
  #upstreamBase;

  constructor({ accounts, now = Date.now, upstreamBase = CODEX_CHATGPT_BASE }) {
    this.#accounts = accounts;
    this.#now = now;
    this.#upstreamBase = upstreamBase;
  }

  /** Accounts of `pool` that may take a request now, best first, with the reason any were left out. */
  #ordered(channel, conversation) {
    const pool = channel.pool;
    const now = this.#now();
    const rows = this.#accounts.rows();
    const wanted = pool.accountIds.length > 0
      ? pool.accountIds.map(id => rows.find(row => row.id === id)).filter(Boolean)
      : rows;
    const usable = wanted.filter(row => !row.disabled && !row.requiresReauth);
    const floor = pool.floorPercent ?? 0;
    const headroom = row => 100 - usedPercentOf(row.quota, now);
    let eligible = usable.filter(row => headroom(row) > floor);
    // Every account is at its floor: still try them (soonest reset first) so the client sees the upstream's own limit error.
    if (eligible.length === 0) {
      const resetOf = row => Math.min(Infinity, ...(row.quota?.windows ?? []).map(w => w.resetAt ?? Infinity));
      eligible = [...usable].sort((a, b) => resetOf(a) - resetOf(b));
    } else if (pool.strategy === 'auto') {
      eligible.sort((a, b) => headroom(b) - headroom(a) || (a.lastUsedAt ?? 0) - (b.lastUsedAt ?? 0));
    } else if (pool.strategy === 'round-robin') {
      const start = (this.#cursor.get(channel.id) ?? 0) % eligible.length;
      this.#cursor.set(channel.id, start + 1);
      eligible = [...eligible.slice(start), ...eligible.slice(0, start)];
    }
    // ordered: keep pool.accountIds order (or registry order when the pool names no accounts).

    if (conversation && pool.affinity !== false) {
      const stuck = this.#affinity.get(`${channel.id}::${conversation}`);
      const index = eligible.findIndex(row => row.id === stuck);
      if (index > 0) eligible = [eligible[index], ...eligible.slice(0, index), ...eligible.slice(index + 1)];
    }
    return eligible;
  }

  /**
   * Expands a gateway route whose channel has a pool into per-account candidates; other routes
   * pass through unchanged. Accounts whose token cannot be refreshed are skipped (and marked
   * for re-auth by the registry). Throws `pool-empty` when no account can serve.
   */
  async expand(route, { headers, promptCacheKey } = {}) {
    if (!route?.channel?.pool) return route;
    const channel = route.channel;
    // Codex names the conversation in a header; the DSH engine only in the body's prompt_cache_key.
    const conversation = AFFINITY_HEADERS.map(name => headers?.[name]).find(value => typeof value === 'string' && value)
      ?? (typeof promptCacheKey === 'string' && promptCacheKey ? promptCacheKey : null);
    const candidates = [];
    for (const row of this.#ordered(channel, conversation)) {
      if (candidates.length >= MAX_POOL_CANDIDATES) break;
      let tokens;
      try { tokens = await this.#accounts.freshTokens(row.id); } catch { continue; }
      candidates.push({ channel: this.#virtualChannel(channel, row, tokens, conversation), token: tokens.access });
    }
    if (candidates.length === 0) throw new AgentError('pool-empty', 'no usable ChatGPT account in this pool');
    const [first, ...rest] = candidates;
    return { ...route, channel: first.channel, token: first.token, fallbacks: [...rest, ...(route.fallbacks ?? [])] };
  }

  /**
   * One account as a gateway channel: the pool's models and slots, the ChatGPT Codex base, bearer
   * auth and the headers the ChatGPT backend wants. The id is unique per account, so the gateway's
   * per-candidate cooldown applies to one account, not the whole pool.
   */
  #virtualChannel(channel, row, tokens, conversation) {
    const { pool: _pool, ...rest } = channel;
    return {
      ...rest,
      id: `${channel.id}~${row.id}`,
      name: `${channel.name} · ${row.email}`,
      endpoints: { responses: this.#upstreamBase },
      authHeader: 'bearer',
      headers: { ...(channel.headers ?? {}), 'chatgpt-account-id': tokens.chatgptAccountId, originator: CODEX_ORIGINATOR },
      // Read back by observe(); never sent upstream (the gateway only sends `headers`).
      poolAccountId: row.id,
      poolChannelId: channel.id,
      ...(conversation ? { poolConversation: conversation } : {}),
    };
  }

  /** Gateway feedback for one upstream response: quota, rejected tokens, conversation affinity. */
  observe({ channel, status, headers }) {
    const id = channel?.poolAccountId;
    if (!id) return;
    const quota = quotaFromHeaders(headers, this.#now());
    if (quota) this.#accounts.noteQuota(id, quota);
    else this.#accounts.noteUsed(id);
    if (status === 401) this.#accounts.markStale(id);
    if (status >= 200 && status < 300 && channel.poolConversation) {
      const key = `${channel.poolChannelId}::${channel.poolConversation}`;
      this.#affinity.delete(key);
      this.#affinity.set(key, id);
      if (this.#affinity.size > AFFINITY_LIMIT) this.#affinity.delete(this.#affinity.keys().next().value);
    }
  }
}
