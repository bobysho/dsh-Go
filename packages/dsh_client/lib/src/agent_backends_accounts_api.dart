part of 'agent_backends_api.dart';

/// ChatGPT account-pool operations on [AgentChannel]: accounts signed in with a
/// ChatGPT plan that a pool channel ([ModelChannel.pool]) spreads Codex traffic
/// over. The Host never sends a token back; a reply only describes accounts.
extension AgentChannelCodexAccountsApi on AgentChannel {
  /// Every account on the Host, with plan and last quota snapshot.
  Future<List<CodexAccount>> codexAccounts() async => _codexAccountsOf(await request('codex-accounts', {}));

  /// Imports accounts from [data]: the text of a Codex `auth.json`, a
  /// CLIProxyAPI / cockpit export, or a JSON list of either. An account already
  /// on the Host only takes the imported tokens when they expire later.
  Future<CodexAccountImportResult> importCodexAccounts(String data) async => CodexAccountImportResult.fromJson(
    await request('codex-account-import', {'data': data}, timeout: const Duration(minutes: 1)),
  );

  /// Sets the note ([note] empty clears it) and/or whether the pool skips the account.
  Future<CodexAccount> updateCodexAccount(String id, {String? note, bool? disabled}) async => CodexAccount.fromJson(
    asMapOrEmpty(
      await request('codex-account-update', {'accountId': id, 'note': ?note, 'disabled': ?disabled}),
    )['account'],
  );

  /// Forgets the account and its tokens on the Host.
  Future<void> removeCodexAccount(String id) => request('codex-account-remove', {'accountId': id});

  /// Where a local client (the DSH engine) calls pool channel [channelId], with its pool key as the
  /// bearer token: a loopback address on the Host, which also starts the gateway when it is down.
  Future<String> codexPoolEndpoint(String channelId) async =>
      asString(asMapOrEmpty(await request('codex-pool-endpoint', {'channelId': channelId}))['baseUrl']) ?? '';

  /// The upstream model catalog of [accountIds] (empty: every enabled account), merged per model;
  /// what a pool channel can offer is read here rather than typed.
  Future<CodexModelCatalog> codexAccountModels({List<String> accountIds = const []}) async =>
      CodexModelCatalog.fromJson(
        await request('codex-account-models', {'accountIds': accountIds}, timeout: const Duration(minutes: 2)),
      );

  /// Refreshes the token when due and reads the quota of one account, or of
  /// every enabled account when [id] is null (then the whole list comes back).
  Future<List<CodexAccount>> refreshCodexAccounts({String? id}) async {
    final reply = asMapOrEmpty(
      await request('codex-account-refresh', {'accountId': ?id}, timeout: const Duration(minutes: 3)),
    );
    if (asMap(reply['account']) case final one?) return [CodexAccount.fromJson(one)];
    return _codexAccountsOf(reply);
  }
}

List<CodexAccount> _codexAccountsOf(Object? reply) =>
    asListOrEmpty(asMapOrEmpty(reply)['accounts']).map(CodexAccount.fromJson).toList(growable: false);

/// One ChatGPT-plan account in the Host's pool registry.
class CodexAccount {
  const CodexAccount({
    required this.id,
    required this.email,
    this.planType,
    this.chatgptAccountId = '',
    this.note = '',
    this.disabled = false,
    this.requiresReauth = false,
    this.reauthReason,
    this.tokenExpiresAt,
    this.windows = const [],
    this.usedPercent,
    this.quotaError,
    this.lastUsedAt,
  });

  factory CodexAccount.fromJson(Object? json) {
    final map = asMapOrEmpty(json);
    final quota = asMapOrEmpty(map['quota']);
    return CodexAccount(
      id: asString(map['id']) ?? '',
      email: asString(map['email']) ?? '',
      planType: _nonEmptyString(map['planType']),
      chatgptAccountId: asString(map['chatgptAccountId']) ?? '',
      note: asString(map['note']) ?? '',
      disabled: asBool(map['disabled']) ?? false,
      requiresReauth: asBool(map['requiresReauth']) ?? false,
      reauthReason: _nonEmptyString(map['reauthReason']),
      tokenExpiresAt: _epochMs(map['tokenExpiresAt']),
      windows: asListOrEmpty(quota['windows']).map(CodexQuotaWindow.fromJson).toList(growable: false),
      usedPercent: asInt(map['usedPercent']),
      quotaError: _nonEmptyString(asMapOrEmpty(map['quotaError'])['message']),
      lastUsedAt: _epochMs(map['lastUsedAt']),
    );
  }

  /// Local id on the Host (`acct-` + 10 hex), what [ModelChannelPool.accountIds] lists.
  final String id;
  final String email;

  /// ChatGPT plan as the upstream reports it: `free`, `plus`, `pro`, `team`, ...; null until known.
  final String? planType;

  /// The ChatGPT workspace/account id the upstream calls go out under.
  final String chatgptAccountId;
  final String note;

  /// Skipped by every pool while true.
  final bool disabled;

  /// The refresh token is spent or missing: sign in or import again. [reauthReason] says which.
  final bool requiresReauth;
  final String? reauthReason;

  /// When the current access token expires (the Host refreshes it shortly before).
  final DateTime? tokenExpiresAt;

  /// Quota windows: `primary` (5 hours on paid plans, 30 days on Free) and `secondary` (weekly).
  final List<CodexQuotaWindow> windows;

  /// Highest used percent (0-100) across windows that have not reset yet; null when never read.
  final int? usedPercent;

  /// Why the last quota read failed, when it did.
  final String? quotaError;
  final DateTime? lastUsedAt;
}

/// One quota window of a [CodexAccount].
class CodexQuotaWindow {
  const CodexQuotaWindow({required this.kind, required this.usedPercent, this.windowMinutes, this.resetAt});

  factory CodexQuotaWindow.fromJson(Object? json) {
    final map = asMapOrEmpty(json);
    return CodexQuotaWindow(
      kind: asString(map['kind']) ?? 'primary',
      usedPercent: asInt(map['usedPercent']) ?? 0,
      windowMinutes: asInt(map['windowMinutes']),
      resetAt: _epochMs(map['resetAt']),
    );
  }

  /// `primary` or `secondary`.
  final String kind;

  /// Share of the window used, 0-100.
  final int usedPercent;

  /// Window length in minutes (300 = 5 hours, 10080 = a week, 43200 = 30 days).
  final int? windowMinutes;
  final DateTime? resetAt;
}

/// What an import changed, and the accounts after it.
class CodexAccountImportResult {
  const CodexAccountImportResult({this.added = 0, this.updated = 0, this.accounts = const []});

  factory CodexAccountImportResult.fromJson(Object? json) {
    final map = asMapOrEmpty(json);
    return CodexAccountImportResult(
      added: asInt(map['added']) ?? 0,
      updated: asInt(map['updated']) ?? 0,
      accounts: _codexAccountsOf(map),
    );
  }

  final int added;
  final int updated;
  final List<CodexAccount> accounts;
}

/// The merged Codex model catalog of some pool accounts.
class CodexModelCatalog {
  const CodexModelCatalog({this.models = const [], this.asked = 0, this.failed = const []});

  factory CodexModelCatalog.fromJson(Object? json) {
    final map = asMapOrEmpty(json);
    return CodexModelCatalog(
      models: asListOrEmpty(map['models']).map(CodexCatalogModel.fromJson).toList(growable: false),
      asked: asInt(map['asked']) ?? 0,
      failed: [for (final each in asListOrEmpty(map['failed'])) ?asString(asMapOrEmpty(each)['email'])],
    );
  }

  /// In the upstream's priority order.
  final List<CodexCatalogModel> models;

  /// How many accounts were asked.
  final int asked;

  /// Emails of the accounts whose catalog could not be read.
  final List<String> failed;
}

/// One model of a [CodexModelCatalog].
class CodexCatalogModel {
  const CodexCatalogModel({
    required this.id,
    required this.name,
    this.listed = false,
    this.contextWindow,
    this.accounts = 0,
  });

  factory CodexCatalogModel.fromJson(Object? json) {
    final map = asMapOrEmpty(json);
    final id = asString(map['id']) ?? '';
    return CodexCatalogModel(
      id: id,
      name: _nonEmptyString(map['name']) ?? id,
      listed: asBool(map['listed']) ?? false,
      contextWindow: asInt(map['contextWindow']),
      accounts: asInt(map['accounts']) ?? 0,
    );
  }

  /// The model id requests name (the catalog's slug).
  final String id;
  final String name;

  /// Shown in Codex's own picker; hidden ones are internal or preview models.
  final bool listed;

  /// Context window in tokens, when the catalog says.
  final int? contextWindow;

  /// How many of the asked accounts can use it.
  final int accounts;
}

/// How a pool channel spreads requests over accounts.
class ModelChannelPool {
  const ModelChannelPool({
    this.accountIds = const [],
    this.strategy = 'auto',
    this.floorPercent = 0,
    this.affinity = true,
  });

  factory ModelChannelPool.fromJson(Object? json) {
    final map = asMapOrEmpty(json);
    return ModelChannelPool(
      accountIds: asStringList(map['accountIds']),
      strategy: _nonEmptyString(map['strategy']) ?? 'auto',
      floorPercent: asInt(map['floorPercent']) ?? 0,
      affinity: asBool(map['affinity']) ?? true,
    );
  }

  /// Accounts in the pool; empty means every enabled account on the Host.
  final List<String> accountIds;

  /// `auto` (most quota left first), `round-robin`, or `ordered` ([accountIds] order, the rest as backups).
  final String strategy;

  /// 0-50: an account with less than this share of quota left is skipped.
  final int floorPercent;

  /// One conversation stays on one account (keeps the upstream prompt cache warm).
  final bool affinity;

  Map<String, Object?> toJson() => {
    'accountIds': accountIds,
    'strategy': strategy,
    if (floorPercent > 0) 'floorPercent': floorPercent,
    if (!affinity) 'affinity': false,
  };
}

DateTime? _epochMs(Object? value) {
  final ms = asInt(value);
  return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
}
