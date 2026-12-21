// ChatGPT (Codex) accounts for the account pool: accounts signed in with a
// ChatGPT plan (Free / Plus / Pro / Team) instead of an API key. The gateway
// spreads Codex traffic over them (see codex-pool.js).
//
// Registry: <dataRoot>/codex-accounts.json (0600, temp file + rename) keeps
// only metadata: email, plan, ChatGPT account id, note, disabled flag, re-auth
// state, token expiry and the last quota snapshot. The tokens themselves live
// in the DSH credential store, one entry per account holding access, refresh
// and id token together, so a refresh (which rotates the refresh token)
// replaces all three in one write.
//
// Nothing here ever returns a token to a caller outside the pool router.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { credentialScopeOf, storeFailed, writeJson } from './api-keys.js';
import { AgentError } from './errors.js';

/** Upstream Codex Responses base for ChatGPT-plan accounts (what Codex CLI itself uses when signed in). */
export const CODEX_CHATGPT_BASE = 'https://chatgpt.com/backend-api/codex';
/** Quota windows of a ChatGPT account (5h / weekly, or one 30-day window on Free). */
const USAGE_URL = 'https://chatgpt.com/backend-api/wham/usage';
/** Codex model catalog of one ChatGPT account; what it lists depends on the plan and on client_version. */
const MODELS_URL = 'https://chatgpt.com/backend-api/codex/models';
/**
 * Codex CLI version the catalog is asked for. The upstream hides models newer than the client
 * (client_version=0.1.0 lists none), so this follows a recent Codex release; DSH_CODEX_CLIENT_VERSION overrides it.
 */
const CODEX_CLIENT_VERSION = process.env.DSH_CODEX_CLIENT_VERSION?.trim() || '0.177.4';
/** OpenAI OAuth token endpoint; refresh_token grant rotates the refresh token. */
const TOKEN_URL = 'https://auth.openai.com/oauth/token';
/** Public OAuth client id of the official Codex CLI; refresh must use the client that issued the token. */
const CODEX_CLIENT_ID = 'app_EMoamEEZ73f0CkXaXp7hrann';
/** Header value the ChatGPT backend expects from Codex clients. */
export const CODEX_ORIGINATOR = 'codex_cli_rs';
/** Refresh an access token this long before it expires, so a request never starts on a dying token. */
const REFRESH_SKEW_MS = 5 * 60_000;
/** Upper bound for one upstream call made by this module (refresh / usage). */
const UPSTREAM_TIMEOUT_MS = 20_000;
/** Header-driven quota updates are coalesced into one registry write per this interval. */
const SAVE_DEBOUNCE_MS = 5_000;
/** Imports larger than this many accounts are refused (a frame limit, not a business rule). */
const MAX_ACCOUNTS = 500;
/** JWT claim namespace OpenAI puts ChatGPT identity (plan, account id, user id) under. */
const AUTH_CLAIM = 'https://api.openai.com/auth';
/** JWT claim namespace holding the profile (email) inside access tokens. */
const PROFILE_CLAIM = 'https://api.openai.com/profile';

const bad = message => new AgentError('bad-request', message);
const isObject = value => typeof value === 'object' && value !== null && !Array.isArray(value);
const str = value => (typeof value === 'string' && value.trim() ? value.trim() : undefined);

/** Decodes a JWT payload without verifying it (the upstream verifies; we only read exp and identity). */
export function jwtClaims(token) {
  if (typeof token !== 'string') return {};
  const part = token.split('.')[1];
  if (!part) return {};
  try { return JSON.parse(Buffer.from(part, 'base64url').toString('utf8')) ?? {}; } catch { return {}; }
}

/** Expiry of a JWT in epoch ms, or undefined when it carries none. */
const expiryOf = token => {
  const exp = jwtClaims(token).exp;
  return Number.isFinite(exp) ? exp * 1000 : undefined;
};

/**
 * Normalizes one imported entry. Accepted shapes:
 * - CLIProxyAPI / cockpit export: { email, access_token, refresh_token, id_token, account_id, ... }
 * - Codex auth.json: { tokens: { access_token, refresh_token, id_token, account_id } }
 * - cockpit account: { email, tokens: {...}, account_id }
 * Returns { tokens:{access,refresh,id}, email, chatgptAccountId, userId, planType } or throws bad-request.
 */
function entryOf(raw, index) {
  if (!isObject(raw)) throw bad(`entry ${index + 1} is not an object`);
  const t = isObject(raw.tokens) ? raw.tokens : raw;
  const access = str(t.access_token ?? t.accessToken);
  const refresh = str(t.refresh_token ?? t.refreshToken);
  const id = str(t.id_token ?? t.idToken);
  if (!access && !refresh) throw bad(`entry ${index + 1} has neither an access token nor a refresh token`);
  const idClaims = jwtClaims(id);
  const accessClaims = jwtClaims(access);
  const auth = { ...(isObject(accessClaims[AUTH_CLAIM]) ? accessClaims[AUTH_CLAIM] : {}), ...(isObject(idClaims[AUTH_CLAIM]) ? idClaims[AUTH_CLAIM] : {}) };
  const chatgptAccountId = str(t.account_id ?? t.accountId ?? raw.account_id ?? raw.accountId) ?? str(auth.chatgpt_account_id);
  if (!chatgptAccountId) throw bad(`entry ${index + 1} has no ChatGPT account id`);
  const email = str(raw.email) ?? str(idClaims.email) ?? str(accessClaims[PROFILE_CLAIM]?.email);
  return {
    tokens: { access, refresh, id },
    email: email ?? chatgptAccountId,
    chatgptAccountId,
    // Team workspaces share one ChatGPT account id across members, so identity is account + user.
    userId: str(auth.chatgpt_user_id) ?? str(auth.user_id) ?? str(idClaims.sub) ?? email ?? '',
    planType: str(auth.chatgpt_plan_type) ?? str(raw.plan_type ?? raw.planType),
  };
}

/** Stable local id for an account: short hash of ChatGPT account id + user. */
const accountIdOf = (chatgptAccountId, userId) =>
  `acct-${createHash('sha256').update(`${chatgptAccountId}|${userId}`).digest('hex').slice(0, 10)}`;

/**
 * Turns either the `wham/usage` body or `x-codex-*` response headers into one quota snapshot:
 * { planType?, limitReached, windows: [{ kind: 'primary'|'secondary', usedPercent (0-100), windowMinutes?, resetAt? (epoch ms) }], fetchedAt }
 */
export function quotaFromUsage(body, now = Date.now()) {
  const limit = isObject(body?.rate_limit) ? body.rate_limit : {};
  const windows = [];
  for (const kind of ['primary', 'secondary']) {
    const w = limit[`${kind}_window`];
    if (!isObject(w)) continue;
    const resetAt = Number.isFinite(w.reset_at) ? w.reset_at * 1000
      : (Number.isFinite(w.reset_after_seconds) ? now + w.reset_after_seconds * 1000 : undefined);
    windows.push({
      kind,
      usedPercent: Math.max(0, Math.min(100, Number(w.used_percent) || 0)),
      ...(Number.isFinite(w.limit_window_seconds) ? { windowMinutes: Math.round(w.limit_window_seconds / 60) } : {}),
      ...(resetAt === undefined ? {} : { resetAt }),
    });
  }
  return {
    ...(str(body?.plan_type) ? { planType: body.plan_type } : {}),
    limitReached: limit.limit_reached === true || limit.allowed === false,
    windows,
    fetchedAt: now,
  };
}

/** Same snapshot from the `x-codex-*` headers the ChatGPT backend sends with every Codex response; undefined when absent. */
export function quotaFromHeaders(headers, now = Date.now()) {
  const get = name => (typeof headers?.get === 'function' ? headers.get(name) : headers?.[name]) ?? null;
  if (get('x-codex-primary-used-percent') === null) return undefined;
  const windows = [];
  for (const kind of ['primary', 'secondary']) {
    const minutes = Number(get(`x-codex-${kind}-window-minutes`));
    const used = get(`x-codex-${kind}-used-percent`);
    // Free plans report an empty secondary window as 0 minutes.
    if (used === null || !(minutes > 0)) continue;
    const resetAtSec = Number(get(`x-codex-${kind}-reset-at`));
    const resetAfter = Number(get(`x-codex-${kind}-reset-after-seconds`));
    const resetAt = resetAtSec > 0 ? resetAtSec * 1000 : (resetAfter >= 0 ? now + resetAfter * 1000 : undefined);
    windows.push({
      kind,
      usedPercent: Math.max(0, Math.min(100, Number(used) || 0)),
      windowMinutes: minutes,
      ...(resetAt === undefined ? {} : { resetAt }),
    });
  }
  const plan = get('x-codex-plan-type');
  return { ...(plan ? { planType: plan } : {}), limitReached: false, windows, fetchedAt: now };
}

/** Highest used percent across windows that have not reset yet (0 when unknown). */
export function usedPercentOf(quota, now = Date.now()) {
  if (!quota?.windows?.length) return 0;
  return Math.max(0, ...quota.windows.filter(w => !(w.resetAt <= now)).map(w => w.usedPercent));
}

/** Account registry + token keeper for ChatGPT-plan Codex accounts. */
export class CodexAccounts {
  #file;
  #tokens;
  #ref;
  #fetch;
  #now;
  #debug;
  #urls;
  /** accountId -> in-flight refresh promise, so concurrent requests refresh a rotating token once. */
  #refreshing = new Map();
  /** Accounts whose access token the upstream rejected (401); refreshed before next use. */
  #stale = new Set();
  /** Cached registry; header updates mutate it and are flushed by #scheduleSave. */
  #cache;
  #saveTimer = null;

  constructor({ module, dataRoot, debug = () => {}, fetchImpl = globalThis.fetch, now = Date.now, urls = {} }) {
    if (typeof module?.fileChannelTokens !== 'function') throw new AgentError('unsupported', 'credential store unavailable');
    this.#file = join(dataRoot, 'codex-accounts.json');
    this.#tokens = module.fileChannelTokens(undefined, debug);
    const scope = credentialScopeOf(dataRoot);
    this.#ref = id => module.channelTokenRef(`dsh-go-acct-${scope}-${id}`);
    this.#fetch = fetchImpl;
    this.#now = now;
    this.#debug = debug;
    this.#urls = { token: urls.token ?? TOKEN_URL, usage: urls.usage ?? USAGE_URL, models: urls.models ?? MODELS_URL };
  }

  #read() {
    if (this.#cache) return this.#cache;
    try {
      const parsed = JSON.parse(readFileSync(this.#file, 'utf8'));
      this.#cache = { accounts: Array.isArray(parsed?.accounts) ? parsed.accounts : [] };
    } catch (error) {
      if (error.code !== 'ENOENT') throw storeFailed();
      this.#cache = { accounts: [] };
    }
    return this.#cache;
  }

  #write() {
    clearTimeout(this.#saveTimer);
    this.#saveTimer = null;
    writeJson(this.#file, this.#read());
  }

  /** Coalesces frequent quota updates (one per upstream response) into one write. */
  #scheduleSave() {
    if (this.#saveTimer) return;
    this.#saveTimer = setTimeout(() => {
      this.#saveTimer = null;
      try { writeJson(this.#file, this.#read()); } catch { this.#debug('codex accounts: quota save failed'); }
    }, SAVE_DEBOUNCE_MS);
    this.#saveTimer.unref?.();
  }

  /** Writes pending quota updates now (hub shutdown). */
  flush() {
    if (this.#saveTimer) this.#write();
  }

  #find(id) {
    const account = this.#read().accounts.find(each => each.id === id);
    if (!account) throw new AgentError('unknown-account', 'no such account on this host');
    return account;
  }

  #readTokens(id) {
    const raw = this.#tokens.read(this.#ref(id));
    if (!raw) return undefined;
    try {
      const { a, r, i } = JSON.parse(raw);
      return { access: a, refresh: r, id: i };
    } catch { return undefined; }
  }

  #writeTokens(id, { access, refresh, id: idToken }) {
    const value = JSON.stringify({ a: access, r: refresh, i: idToken });
    const ref = this.#ref(id);
    this.#tokens.write(ref, value);
    if (this.#tokens.read(ref) !== value) throw storeFailed();
  }

  /** Public view of one account: never a token. */
  #view(account) {
    const now = this.#now();
    return {
      id: account.id,
      email: account.email,
      ...(account.planType ? { planType: account.planType } : {}),
      chatgptAccountId: account.chatgptAccountId,
      ...(account.note ? { note: account.note } : {}),
      ...(account.disabled ? { disabled: true } : {}),
      ...(account.requiresReauth ? { requiresReauth: true, reauthReason: account.reauthReason ?? null } : {}),
      ...(account.tokenExpiresAt ? { tokenExpiresAt: account.tokenExpiresAt } : {}),
      ...(account.quota ? { quota: account.quota, usedPercent: usedPercentOf(account.quota, now) } : {}),
      ...(account.quotaError ? { quotaError: account.quotaError } : {}),
      ...(account.lastUsedAt ? { lastUsedAt: account.lastUsedAt } : {}),
      createdAt: account.createdAt,
    };
  }

  list() {
    return { accounts: this.#read().accounts.map(account => this.#view(account)) };
  }

  /** Raw registry rows for the pool router (metadata only; tokens come from freshTokens). */
  rows() {
    return this.#read().accounts;
  }

  /**
   * Imports accounts from a JSON text or value (array, { accounts: [...] }, or one object).
   * An existing account (same ChatGPT account + user) takes the imported tokens only when they
   * expire later than the stored ones, so an older export never overwrites rotated tokens.
   */
  import(data) {
    let value = data;
    if (typeof value === 'string') {
      try { value = JSON.parse(value); } catch { throw bad('import data is not valid JSON'); }
    }
    const list = Array.isArray(value) ? value : (Array.isArray(value?.accounts) ? value.accounts : [value]);
    if (list.length === 0) throw bad('import data has no accounts');
    if (list.length > MAX_ACCOUNTS) throw bad(`at most ${MAX_ACCOUNTS} accounts per import`);
    const entries = list.map(entryOf);
    const store = this.#read();
    const now = this.#now();
    let added = 0;
    let updated = 0;
    for (const entry of entries) {
      const id = accountIdOf(entry.chatgptAccountId, entry.userId);
      const expiresAt = expiryOf(entry.tokens.access);
      const existing = store.accounts.find(each => each.id === id);
      if (existing) {
        const newer = (expiresAt ?? 0) > (existing.tokenExpiresAt ?? 0) || !this.#readTokens(id);
        if (newer) {
          this.#writeTokens(id, entry.tokens);
          existing.tokenExpiresAt = expiresAt;
          delete existing.requiresReauth;
          delete existing.reauthReason;
          this.#stale.delete(id);
        }
        existing.email = entry.email;
        if (entry.planType) existing.planType = entry.planType;
        updated += 1;
        continue;
      }
      this.#writeTokens(id, entry.tokens);
      store.accounts.push({
        id,
        email: entry.email,
        ...(entry.planType ? { planType: entry.planType } : {}),
        chatgptAccountId: entry.chatgptAccountId,
        ...(expiresAt ? { tokenExpiresAt: expiresAt } : {}),
        createdAt: now,
      });
      added += 1;
    }
    this.#write();
    return { added, updated, ...this.list() };
  }

  /** Edits the note and the disabled flag; other fields are owned by sign-in and quota. */
  update(id, { note, disabled } = {}) {
    const account = this.#find(id);
    if (note !== undefined) {
      if (note === null || note === '') delete account.note;
      else if (typeof note === 'string' && note.length <= 512) account.note = note;
      else throw bad('note is text up to 512 characters');
    }
    if (disabled !== undefined) {
      if (disabled === true) account.disabled = true;
      else delete account.disabled;
    }
    this.#write();
    return { account: this.#view(account) };
  }

  remove(id) {
    const store = this.#read();
    this.#find(id);
    store.accounts = store.accounts.filter(each => each.id !== id);
    this.#tokens.erase(this.#ref(id));
    this.#stale.delete(id);
    this.#write();
    return {};
  }

  /** Marks an account whose access token the upstream just rejected; the next use refreshes first. */
  markStale(id) {
    this.#stale.add(id);
  }

  /** Records a quota snapshot read from response headers (no write per request; see #scheduleSave). */
  noteQuota(id, quota) {
    const account = this.#read().accounts.find(each => each.id === id);
    if (!account || !quota) return;
    account.quota = quota;
    delete account.quotaError;
    if (quota.planType) account.planType = quota.planType;
    account.lastUsedAt = this.#now();
    this.#scheduleSave();
  }

  /** Records that a request went out on an account (for least-recently-used ordering). */
  noteUsed(id) {
    const account = this.#read().accounts.find(each => each.id === id);
    if (account) account.lastUsedAt = this.#now();
  }

  async #post(url, body) {
    return this.#fetch(url, {
      method: 'POST',
      headers: { 'content-type': 'application/json', accept: 'application/json' },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    });
  }

  /** One refresh_token grant; rotated tokens are stored before anyone can use them. */
  async #refresh(account, tokens) {
    if (!tokens.refresh) {
      this.#needsReauth(account, 'no-refresh-token');
      throw new AgentError('account-reauth-required', 'this account has no refresh token; sign in again');
    }
    let res;
    try {
      res = await this.#post(this.#urls.token, {
        client_id: CODEX_CLIENT_ID,
        grant_type: 'refresh_token',
        refresh_token: tokens.refresh,
        scope: 'openid profile email',
      });
    } catch (error) {
      // Network trouble says nothing about the token; keep the account usable for a later try.
      throw new AgentError('account-refresh-failed', `token refresh failed: ${error?.name ?? 'network error'}`);
    }
    if (!res.ok) {
      let detail = '';
      try { detail = (await res.text()).slice(0, 300); } catch {}
      // 400/401 on a refresh grant means the refresh token is spent (reused, revoked or expired).
      if (res.status === 400 || res.status === 401) {
        const reason = /reused/i.test(detail) ? 'refresh-token-reused' : (/expired/i.test(detail) ? 'refresh-token-expired' : 'refresh-token-invalid');
        this.#needsReauth(account, reason);
        throw new AgentError('account-reauth-required', `sign in again (${reason})`);
      }
      throw new AgentError('account-refresh-failed', `token refresh failed with HTTP ${res.status}`);
    }
    const body = await res.json();
    const next = {
      access: str(body.access_token) ?? tokens.access,
      // The grant rotates the refresh token; keep the old one only if the server did not send a new one.
      refresh: str(body.refresh_token) ?? tokens.refresh,
      id: str(body.id_token) ?? tokens.id,
    };
    this.#writeTokens(account.id, next);
    account.tokenExpiresAt = expiryOf(next.access);
    const plan = jwtClaims(next.id)[AUTH_CLAIM]?.chatgpt_plan_type;
    if (plan) account.planType = plan;
    delete account.requiresReauth;
    delete account.reauthReason;
    this.#stale.delete(account.id);
    this.#write();
    return next;
  }

  #needsReauth(account, reason) {
    account.requiresReauth = true;
    account.reauthReason = reason;
    this.#write();
  }

  /**
   * Access token + ChatGPT account id ready for an upstream call, refreshing first when the token
   * expires within REFRESH_SKEW_MS or the upstream rejected it. Concurrent callers share one refresh,
   * because a second refresh with the same (already rotated) refresh token would kill the account.
   */
  async freshTokens(id, { force = false } = {}) {
    const account = this.#find(id);
    const pending = this.#refreshing.get(id);
    if (pending) return pending;
    const tokens = this.#readTokens(id);
    if (!tokens) {
      this.#needsReauth(account, 'tokens-missing');
      throw new AgentError('account-reauth-required', 'this account has no stored tokens; import or sign in again');
    }
    const expiresAt = expiryOf(tokens.access) ?? 0;
    const due = force || this.#stale.has(id) || !tokens.access || expiresAt - this.#now() < REFRESH_SKEW_MS;
    if (!due) return { access: tokens.access, chatgptAccountId: account.chatgptAccountId };
    const run = this.#refresh(account, tokens)
      .then(next => ({ access: next.access, chatgptAccountId: account.chatgptAccountId }))
      .finally(() => this.#refreshing.delete(id));
    this.#refreshing.set(id, run);
    return run;
  }

  /** Reads the quota windows of one account from wham/usage (refreshing its token when due). */
  async refreshQuota(id) {
    const account = this.#find(id);
    try {
      const { access, chatgptAccountId } = await this.freshTokens(id);
      let res = await this.#usage(access, chatgptAccountId);
      if (res.status === 401) {
        // The token looked valid but was revoked: one forced refresh, then give up.
        const again = await this.freshTokens(id, { force: true });
        res = await this.#usage(again.access, chatgptAccountId);
      }
      if (!res.ok) throw new AgentError('quota-unavailable', `usage query failed with HTTP ${res.status}`);
      const quota = quotaFromUsage(await res.json(), this.#now());
      account.quota = quota;
      if (quota.planType) account.planType = quota.planType;
      delete account.quotaError;
    } catch (error) {
      account.quotaError = { code: error?.code ?? 'quota-unavailable', message: String(error?.message ?? error).slice(0, 300), at: this.#now() };
    }
    this.#write();
    return { account: this.#view(account) };
  }

  /** Refreshes quota for one account or, without an id, for every enabled account one after another. */
  async refresh(id) {
    if (id !== undefined) return this.refreshQuota(id);
    for (const account of [...this.#read().accounts]) {
      if (account.disabled) continue;
      await this.refreshQuota(account.id);
    }
    return this.list();
  }

  /**
   * The upstream model catalog of the given accounts (none given: every enabled account), merged:
   * { models: [{ id, name, listed, contextWindow?, accounts }], asked, failed: [{ accountId, email, error }] }.
   * `accounts` counts how many of the asked accounts can use the model; `listed` is the catalog's
   * own "show in the picker" flag (hidden ones are internal or preview models). Ordered by the
   * catalog's priority. A failing account is reported, never fatal, so one bad account does not
   * hide the others' models.
   */
  async models(ids) {
    const rows = this.#read().accounts;
    const asked = ids?.length ? ids.map(id => this.#find(id)) : rows.filter(row => !row.disabled && !row.requiresReauth);
    const merged = new Map();
    const failed = [];
    for (const account of asked) {
      try {
        const { access, chatgptAccountId } = await this.freshTokens(account.id);
        const url = `${this.#urls.models}?client_version=${encodeURIComponent(CODEX_CLIENT_VERSION)}`;
        const res = await this.#fetch(url, {
          headers: { authorization: `Bearer ${access}`, 'chatgpt-account-id': chatgptAccountId, originator: CODEX_ORIGINATOR, accept: 'application/json' },
          signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
        });
        if (res.status === 401) this.markStale(account.id);
        if (!res.ok) throw new AgentError('models-unavailable', `model catalog failed with HTTP ${res.status}`);
        const body = await res.json();
        for (const model of Array.isArray(body?.models) ? body.models : []) {
          const id = str(model?.slug);
          if (!id) continue;
          const entry = merged.get(id) ?? {
            id,
            name: str(model.display_name) ?? id,
            listed: model.visibility === 'list',
            ...(Number.isFinite(model.context_window) ? { contextWindow: model.context_window } : {}),
            priority: Number.isFinite(model.priority) ? model.priority : Number.MAX_SAFE_INTEGER,
            accounts: 0,
          };
          entry.accounts += 1;
          merged.set(id, entry);
        }
      } catch (error) {
        failed.push({ accountId: account.id, email: account.email, error: String(error?.message ?? error).slice(0, 200) });
      }
    }
    const models = [...merged.values()].sort((a, b) => a.priority - b.priority).map(({ priority: _p, ...rest }) => rest);
    return { models, asked: asked.length, failed };
  }

  #usage(access, chatgptAccountId) {
    return this.#fetch(this.#urls.usage, {
      headers: {
        authorization: `Bearer ${access}`,
        'chatgpt-account-id': chatgptAccountId,
        originator: CODEX_ORIGINATOR,
        accept: 'application/json',
      },
      signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    });
  }
}
