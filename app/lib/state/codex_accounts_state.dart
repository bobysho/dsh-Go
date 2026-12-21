// ChatGPT account pool: accounts signed in with a ChatGPT plan, kept on the
// Host, and the pool channels that spread Codex traffic over them. The Host
// keeps the tokens; the App only ever sees the account descriptions.

import 'dart:async';
import 'dart:math';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agent_backend_state.dart' show agentBackendsConnectionProvider;
import 'model_channels_state.dart' show modelChannelActionsProvider, modelChannelsProvider;
import 'providers_state.dart' show CustomProvider, ProviderDraft, customProvidersProvider, normalizeBaseUrl, providerActionsProvider;

/// A new random pool key (what the DSH engine presents to the pool): 48 hex digits behind a prefix.
String _newPoolKey() {
  final random = Random.secure();
  return 'dsh-pool-${List.generate(24, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
}

/// The active Host's pool accounts; null without a connection that reaches
/// agents, or from a Host that predates the account pool (`unknown-op`).
final codexAccountsProvider = FutureProvider.autoDispose<List<CodexAccount>?>((ref) async {
  final connection = ref.watch(agentBackendsConnectionProvider);
  if (connection == null || !connection.client.canReachAgentBackends) return null;
  final channel = connection.client.openAgentChannel();
  try {
    return await channel.codexAccounts();
  } on DshRemoteException catch (error) {
    if (error.code == 'agent-backends/unknown-op') return null;
    rethrow;
  } finally {
    unawaited(channel.dispose());
  }
}, retry: (_, _) => null);

/// What the App does to pool accounts and pool channels on the active Host.
/// Each call opens its own agent channel; the account list (and, for pool
/// channels, the channel list) is read again after a change.
class CodexAccountActions {
  CodexAccountActions(this._ref);

  final Ref _ref;

  Future<T> _ask<T>(Future<T> Function(AgentChannel channel) run, {bool channels = false, bool changes = true}) async {
    final connection = _ref.read(agentBackendsConnectionProvider);
    if (connection == null) throw const DshTransportException('not connected');
    final channel = connection.client.openAgentChannel();
    try {
      return await run(channel);
    } finally {
      unawaited(channel.dispose());
      if (changes) _ref.invalidate(codexAccountsProvider);
      if (channels) _ref.invalidate(modelChannelsProvider);
    }
  }

  /// Imports the accounts in [data] (JSON text, as exported by cockpit / CLIProxyAPI, or a Codex auth.json).
  Future<CodexAccountImportResult> import(String data) => _ask((channel) => channel.importCodexAccounts(data));

  /// The upstream model catalog of [accountIds] (empty: every enabled account); changes nothing on the Host
  /// beyond refreshing a token that was due.
  Future<CodexModelCatalog> models(List<String> accountIds) =>
      _ask((channel) => channel.codexAccountModels(accountIds: accountIds), changes: false);

  /// Reads quota for one account, or for every enabled account when [id] is null.
  Future<List<CodexAccount>> refresh({String? id}) => _ask((channel) => channel.refreshCodexAccounts(id: id));

  Future<CodexAccount> setDisabled(String id, {required bool disabled}) =>
      _ask((channel) => channel.updateCodexAccount(id, disabled: disabled));

  /// Sets the note; an empty [note] clears it.
  Future<CodexAccount> setNote(String id, String note) => _ask((channel) => channel.updateCodexAccount(id, note: note));

  Future<void> remove(String id) => _ask((channel) => channel.removeCodexAccount(id), channels: true);

  /// Creates a pool channel (no [id]) or replaces one. The Host fixes its upstream (the ChatGPT Codex
  /// backend) and transport (gateway), and makes the pool key itself, so none of them is sent.
  Future<ModelChannel> savePool({
    String? id,
    required String name,
    required List<String> models,
    required ModelChannelPool pool,
    String note = '',
    String? key,
  }) => _ask(
    (channel) => channel.saveModelChannel(
      id: id,
      name: name,
      endpoints: const {},
      models: models,
      note: note,
      pool: pool,
      key: key,
    ),
    channels: true,
  );

  /// The DSH engine route [route] names, when the App has the engine's providers loaded.
  CustomProvider? _dshRoute(String? route) =>
      route == null ? null : _ref.read(customProvidersProvider).value?.providers.where((p) => p.id == route).firstOrNull;

  /// The engine-side provider for a pool: Responses API at the pool's loopback address, the pool's models.
  ProviderDraft _poolDraft(ModelChannel channel, String baseUrl, {String key = '', Map<String, int> contextWindows = const {}}) =>
      ProviderDraft(
        name: channel.name,
        api: ProviderApi.openaiResponses,
        baseUrl: normalizeBaseUrl(baseUrl, ProviderApi.openaiResponses),
        // Empty keeps the key the engine already holds (an address or model change).
        apiKey: key,
        models: [for (final model in channel.models) ProviderModelSpec(id: model, contextWindow: contextWindows[model])],
      );

  /// Gives pool [channel] to the DSH engine, so its models show in the main chat's model picker (the way
  /// to use a pool where no Codex runs, such as on a phone). A fresh pool key is made here and given to
  /// both sides while it is in hand: the Host stores it for the pool, the engine for its provider; the
  /// Host never sends a key back.
  Future<ModelChannel> givePoolToDsh(ModelChannel channel, {Map<String, int> contextWindows = const {}}) async {
    final key = _newPoolKey();
    final saved = await savePool(
      id: channel.id,
      name: channel.name,
      models: channel.models,
      pool: channel.pool!,
      note: channel.note,
      key: key,
    );
    final baseUrl = await _ask((host) => host.codexPoolEndpoint(saved.id), changes: false);
    final route = await _ref
        .read(providerActionsProvider)
        .save(_poolDraft(saved, baseUrl, key: key, contextWindows: contextWindows), existing: _dshRoute(saved.dsh));
    return _ask((host) => host.noteModelChannelDsh(saved.id, route), channels: true);
  }

  /// Takes pool [channel] back from the DSH engine (its provider goes; the pool stays).
  Future<ModelChannel> takePoolFromDsh(ModelChannel channel) =>
      _ref.read(modelChannelActionsProvider).takeFromDsh(channel);

  /// Brings the engine's provider for pool [channel] in line with the pool: the gateway's address (its
  /// port can change when the preferred one was taken) and the models. Nothing happens when both agree
  /// or the pool is not given to DSH.
  Future<void> syncPoolDsh(ModelChannel channel, {Map<String, int> contextWindows = const {}}) async {
    final existing = _dshRoute(channel.dsh);
    if (existing == null) return;
    final baseUrl = normalizeBaseUrl(
      await _ask((host) => host.codexPoolEndpoint(channel.id), changes: false),
      ProviderApi.openaiResponses,
    );
    final sameModels = existing.models.map((m) => m.id).toList().join('\n') == channel.models.join('\n');
    if (existing.baseUrl == baseUrl && sameModels) return;
    await _ref.read(providerActionsProvider).save(_poolDraft(channel, baseUrl, contextWindows: contextWindows), existing: existing);
  }
}

final codexAccountActionsProvider = Provider<CodexAccountActions>(CodexAccountActions.new);
