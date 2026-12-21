// ChatGPT account pool: accounts signed in with a ChatGPT plan, kept on the
// Host, and the pool channels that spread Codex traffic over them. The Host
// keeps the tokens; the App only ever sees the account descriptions.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agent_backend_state.dart' show agentBackendsConnectionProvider;
import 'model_channels_state.dart' show modelChannelsProvider;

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
  }) => _ask(
    (channel) => channel.saveModelChannel(id: id, name: name, endpoints: const {}, models: models, note: note, pool: pool),
    channels: true,
  );
}

final codexAccountActionsProvider = Provider<CodexAccountActions>(CodexAccountActions.new);
