// ChatGPT account-pool wire behavior through an in-memory AgentChannel: the
// ops the client sends, how replies parse, and the pool field of a channel.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

/// Answers every request with [result] and keeps what was sent.
class _Socket extends StreamView<dynamic> implements WebSocket {
  _Socket() : this._(StreamController<dynamic>(sync: true));
  _Socket._(this.incoming) : super(incoming.stream);
  final StreamController<dynamic> incoming;
  final sent = <Map<String, Object?>>[];
  Object? result;
  @override
  void add(dynamic data) {
    final request = jsonDecode(data as String) as Map<String, Object?>;
    sent.add(request);
    incoming.add(jsonEncode({'id': request['id'], 'ok': true, 'result': result}));
  }

  @override
  Future<void> close([int? code, String? reason]) => incoming.close();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

(_Socket, AgentChannel) fixture() {
  final socket = _Socket();
  final channel = AgentChannel(() async => socket);
  addTearDown(channel.dispose);
  return (socket, channel);
}

const _account = {
  'id': 'acct-0123456789',
  'email': 'a@example.com',
  'planType': 'free',
  'chatgptAccountId': 'ws-1',
  'note': 'spare',
  'disabled': true,
  'tokenExpiresAt': 1800000000000,
  'quota': {
    'limitReached': false,
    'windows': [
      {'kind': 'primary', 'usedPercent': 2, 'windowMinutes': 43200, 'resetAt': 1800059928000},
    ],
    'fetchedAt': 1700000000000,
  },
  'usedPercent': 2,
  'createdAt': 1700000000000,
};

void main() {
  test('account list, import, update, refresh and remove send their ops and parse replies', () async {
    final (socket, channel) = fixture();
    socket.result = {
      'accounts': [_account],
    };
    final listed = await channel.codexAccounts();
    final one = listed.single;
    expect(
      (one.id, one.email, one.planType, one.note, one.disabled, one.usedPercent),
      ('acct-0123456789', 'a@example.com', 'free', 'spare', true, 2),
    );
    expect(one.windows.single.windowMinutes, 43200);
    expect(one.windows.single.resetAt, DateTime.fromMillisecondsSinceEpoch(1800059928000));
    expect(one.requiresReauth, isFalse);

    socket.result = {
      'added': 1,
      'updated': 0,
      'accounts': [_account],
    };
    final imported = await channel.importCodexAccounts('[{"access_token":"x"}]');
    expect((imported.added, imported.updated, imported.accounts.length), (1, 0, 1));

    socket.result = {'account': _account};
    await channel.updateCodexAccount('acct-0123456789', disabled: false);
    final refreshedOne = await channel.refreshCodexAccounts(id: 'acct-0123456789');
    expect(refreshedOne.single.id, 'acct-0123456789');
    socket.result = {
      'accounts': [_account, _account],
    };
    expect(await channel.refreshCodexAccounts(), hasLength(2));
    socket.result = {};
    await channel.removeCodexAccount('acct-0123456789');

    expect(socket.sent.map((r) => r['op']), [
      'codex-accounts',
      'codex-account-import',
      'codex-account-update',
      'codex-account-refresh',
      'codex-account-refresh',
      'codex-account-remove',
    ]);
    expect(socket.sent[1]['data'], '[{"access_token":"x"}]');
    // Only the fields asked for go out; a whole-list refresh sends no accountId.
    expect(socket.sent[2].containsKey('note'), isFalse);
    expect(socket.sent[2]['disabled'], false);
    expect(socket.sent[4].containsKey('accountId'), isFalse);
  });

  test('the model catalog asks for the pool accounts and parses counts, visibility and failures', () async {
    final (socket, channel) = fixture();
    socket.result = {
      'models': [
        {'id': 'gpt-6-luna', 'name': 'GPT-6-Luna', 'listed': true, 'contextWindow': 272000, 'accounts': 2},
        {'id': 'gpt-reserve', 'accounts': 1},
      ],
      'asked': 3,
      'failed': [
        {'accountId': 'acct-0123456789', 'email': 'bad@example.com', 'error': 'HTTP 500'},
      ],
    };
    final catalog = await channel.codexAccountModels(accountIds: const ['acct-0123456789']);
    expect(socket.sent.single['op'], 'codex-account-models');
    expect(socket.sent.single['accountIds'], ['acct-0123456789']);
    expect((catalog.asked, catalog.failed.single), (3, 'bad@example.com'));
    final luna = catalog.models.first;
    expect(
      (luna.id, luna.name, luna.listed, luna.contextWindow, luna.accounts),
      ('gpt-6-luna', 'GPT-6-Luna', true, 272000, 2),
    );
    // A model without a display name shows its id; without a flag it is hidden.
    final reserve = catalog.models.last;
    expect((reserve.name, reserve.listed, reserve.contextWindow), ('gpt-reserve', false, null));
  });

  test('the pool endpoint names the channel and returns only an address', () async {
    final (socket, channel) = fixture();
    socket.result = {'baseUrl': 'http://127.0.0.1:47321/gw/pool-chatgpt-pool/v1'};
    expect(await channel.codexPoolEndpoint('chatgpt-pool'), 'http://127.0.0.1:47321/gw/pool-chatgpt-pool/v1');
    expect((socket.sent.single['op'], socket.sent.single['channelId']), ('codex-pool-endpoint', 'chatgpt-pool'));
  });

  test('a pool channel saves its pool and reads it back; other channels have none', () async {
    final (socket, channel) = fixture();
    socket.result = {
      'channel': {
        'id': 'chatgpt-pool',
        'name': 'ChatGPT pool',
        'endpoints': {'responses': 'https://chatgpt.com/backend-api/codex'},
        'models': ['gpt-5.6-luna'],
        'keyTail': 'abcd',
        'transport': 'gateway',
        'pool': {
          'accountIds': ['acct-0123456789'],
          'strategy': 'round-robin',
          'floorPercent': 5,
        },
        'fits': ['codex'],
        'uses': [],
      },
    };
    final saved = await channel.saveModelChannel(
      name: 'ChatGPT pool',
      endpoints: const {},
      models: const ['gpt-5.6-luna'],
      pool: const ModelChannelPool(accountIds: ['acct-0123456789'], strategy: 'round-robin', floorPercent: 5),
    );
    expect(socket.sent.single['pool'], {
      'accountIds': ['acct-0123456789'],
      'strategy': 'round-robin',
      'floorPercent': 5,
    });
    expect((saved.pool?.strategy, saved.pool?.floorPercent, saved.pool?.affinity), ('round-robin', 5, true));
    // Records compare lists by identity, so the list is checked on its own.
    expect(saved.pool?.accountIds, ['acct-0123456789']);

    socket.result = {
      'channel': {'id': 'deepseek', 'name': 'DeepSeek', 'endpoints': <String, Object?>{}, 'keyTail': 'wxyz'},
    };
    final plain = await channel.saveModelChannel(name: 'DeepSeek', endpoints: const {}, key: 'sk-1');
    expect(plain.pool, isNull);
    expect(socket.sent.last.containsKey('pool'), isFalse);
  });
}
